@preconcurrency import AVFoundation
import CommonCrypto
import CryptoKit
import Foundation
import Testing
@testable import ScreeningKit

/// Opens what the engine locked, the way the page does.
struct Opener {
    var master: Data
    func key(_ use: String, _ count: Int) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: master), info: Data("openscreening \(use) v1".utf8), outputByteCount: count)
    }

    func piece(_ data: Data, rendition: Int, piece: Int) -> Data {
        let start = Data(count: 8) + withUnsafeBytes(of: UInt32(rendition).bigEndian) { Data($0) } + withUnsafeBytes(of: UInt32(piece).bigEndian) { Data($0) }
        let key = key("video", 16).withUnsafeBytes { Data($0) }, data = Data(data)
        var out = Data(count: data.count), used = 0
        let status = out.withUnsafeMutableBytes { o in data.withUnsafeBytes { d in start.withUnsafeBytes { i in key.withUnsafeBytes { k in
            CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding), k.baseAddress, 16, i.baseAddress, d.baseAddress, d.count, o.baseAddress, o.count, &used)
        } } } }
        #expect(status == kCCSuccess)
        return out.prefix(used)
    }

    func chunk(_ data: Data, of file: String, at index: Int) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key("downloads", 32), authenticating: Data("\(file) \(index)".utf8))
    }
}

/// What the film's page says in the clear.
struct Page: Decodable {
    struct Lock: Decodable { var salt: Data, rounds: Int, sealed: Data }
    var details: Data, key: Data?, title: String?, note: String?, lock: Lock?
}

/// Makes a small film with moving stripes, and a tone when `sound` is on.
func clip(seconds: Double, width: Int = 640, height: Int = 360, sound: Bool = true, tones: Range<Int>? = nil) async throws -> URL {
    let url = URL.temporaryDirectory.appending(path: UUID().uuidString + ".mov")
    let writer = try AVAssetWriter(url: url, fileType: .mov)
    let video = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
    writer.add(video)
    let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1])
    if sound { writer.add(audio) }
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)
    // Both tracks at the same time: the writer holds one back until the other has caught up.
    nonisolated(unsafe) let (picture, tone, pool) = (video, audio, adaptor)
    async let pictures: Void = {
        for f in 0..<Int(seconds * 30) {
            while !picture.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            pool.append(stripes(pool.pixelBufferPool!, shift: f * 4), withPresentationTime: CMTime(value: CMTimeValue(f), timescale: 30))
        }
        picture.markAsFinished()
    }()
    async let tones: Void = {
        guard sound else { return }
        for second in tones ?? 0..<Int(seconds) {
            while !tone.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            tone.append(try note(at: second))
        }
        tone.markAsFinished()
    }()
    _ = try await (pictures, tones)
    await writer.finishWriting()
    return url
}

private func stripes(_ pool: CVPixelBufferPool, shift: Int) -> CVPixelBuffer {
    var made: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
    let buffer = made!
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    let row = CVPixelBufferGetBytesPerRow(buffer), base = CVPixelBufferGetBaseAddress(buffer)!, width = CVPixelBufferGetWidth(buffer)
    // Two rows of blocks, copied all the way down: tests run without optimisation.
    let rows = [0, 1].map { odd in (0..<width).map { x in ((x + shift) / 32 + odd) % 2 == 0 ? UInt32(0xE6E6_E6E6) : 0x1919_1919 } }
    for y in 0..<CVPixelBufferGetHeight(buffer) { memcpy(base + y * row, rows[y / 32 % 2], width * 4) }
    return buffer
}

private func note(at second: Int) throws -> CMSampleBuffer {
    let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    let wave = (0..<48_000).map { sin(Float($0) * 0.0576) * 0.2 }
    var block: CMBlockBuffer?, sample: CMSampleBuffer?
    CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: wave.count * 4, blockAllocator: nil, customBlockSource: nil,
                                       offsetToData: 0, dataLength: wave.count * 4, flags: 0, blockBufferOut: &block)
    CMBlockBufferReplaceDataBytes(with: wave, blockBuffer: block!, offsetIntoDestination: 0, dataLength: wave.count * 4)
    CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        allocator: nil, dataBuffer: block!, formatDescription: format.formatDescription, sampleCount: wave.count,
        presentationTimeStamp: CMTime(value: CMTimeValue(second), timescale: 1), packetDescriptions: nil, sampleBufferOut: &sample)
    return sample!
}

extension Library {
    /// The way of the app: shown first, then finished.
    fileprivate func grows(_ ready: Prepared, _ original: Original, _ folder: URL, _ check: ([Rendition]) async throws -> Void) async throws {
        let film = try host(ready, access: .link, page: URL(string: "https://relay.test/mac/\(ready.slug)")!)
        try promise(film, original: Data("here".utf8))
        let waiting = try #require(promised.first), claim = try #require(self.claim(waiting))
        #expect(claim.original == Data("here".utf8) && claim.master == ready.master)
        let work = folder.appending(path: "more")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        // Enough for a smaller version, whatever this Mac's encoder made of the test film.
        let more = try await Studio().encoder.grow(original.film, [.init(size: 360, width: 640, height: 360, bitrate: 800_000)],
                                                   like: claim.details.renditions[0].pieces, first: 2, into: work, master: claim.master)
        for r in more { try FileManager.default.copyItem(at: work.appending(path: r.file), to: folder.appending(path: r.file)) }
        try await check(more)
        try await grow(film, more, from: work, on: nil)
        #expect(promised.isEmpty && find(more[0].file, of: ready.slug) != nil)
    }
}

@Suite(.serialized, .timeLimit(.minutes(2))) struct FilmTests {
    @Test func aConvertedFilmOpensAgainAndHidesEverything() async throws {
        let source = try await clip(seconds: 13)
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: folder) }
        var original = try await Original(source)
        original.captions = [Captions(label: "English", language: "en", vtt: "WEBVTT\n\nsecret words")]
        let ready = try await Studio().prepare(original, title: "My secret title", into: folder)

        let r = try #require(ready.details.renditions.first)
        #expect(ready.details.renditions.count == 1 && r.width == 640 && r.height == 360)
        #expect(r.codecs.hasPrefix("avc1.64") && r.codecs.hasSuffix("mp4a.40.2"))
        #expect(abs(r.pieces.reduce(0) { $0 + $1.duration } - 13) < 0.1)
        #expect(r.pieces.map { $0.duration.rounded() } == [2, 2, 2, 2, 4, 1])

        // Nothing in the stored bytes looks like video.
        let stored = try Data(contentsOf: folder.appending(path: r.file))
        for name in ["ftyp", "moov", "moof", "mdat", "avc1"] { #expect(stored.range(of: Data(name.utf8)) == nil, "\(name)") }

        // Decrypted and joined, the pieces are a normal film again.
        var film = r.header
        let opener = Opener(master: ready.master)
        for (i, p) in r.pieces.enumerated() { film += opener.piece(stored[p.offset..<(p.offset + p.length)], rendition: 0, piece: i) }
        let back = folder.appending(path: "back.mp4")
        try film.write(to: back)
        let info = try await Encoder.inspect(back)
        #expect(info.width == 640 && info.hasAudio && abs(info.duration - 13) < 0.2)
        #expect(!ready.slug.contains("secret"))
    }

    /// Browsers stop where either of them ends: a last piece without sound never played, and the film never counted as finished.
    @Test(arguments: [(13, 0..<11), (9, 0..<7), (5, 0..<8), (9, 3..<9), (8, 0..<8), (8, 0..<4), (4, 0..<8)]) func everyPieceHasPictureAndSound(seconds: Int, tones: Range<Int>) async throws {
        let source = try await clip(seconds: Double(seconds), tones: tones), folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: folder) }
        let ready = try await Studio().prepare(Original(source), title: "Odd sound", into: folder), r = ready.details.renditions[0]
        let stored = try Data(contentsOf: folder.appending(path: r.file))
        var film = r.header
        let opener = Opener(master: ready.master)
        for (i, p) in r.pieces.enumerated() {
            let piece = opener.piece(stored[p.offset..<(p.offset + p.length)], rendition: 0, piece: i)
            #expect(piece.ranges(of: Data("traf".utf8)).count == (p.duration > 2.1 ? 4 : 2), "piece \(i) of \(r.pieces.count), \(p.duration) s")
            film += piece
        }
        let back = folder.appending(path: "back.mp4")
        try film.write(to: back)
        let asset = AVURLAsset(url: back)
        for kind in [AVMediaType.video, .audio] {
            let range = try await #require(asset.loadTracks(withMediaType: kind).first).load(.timeRange)
            #expect(range.start.seconds < 0.05 && abs(range.end.seconds - Double(max(seconds, tones.upperBound))) < 0.05)
        }
    }

    /// A film in two languages has a track for each, and only one of them is on. A camera has them all on.
    @Test func languagesAreAChoice() async throws {
        let source = try await clip(seconds: 2), film = AVMutableMovie(url: source, options: nil), folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: folder) }
        let first = try #require(try await film.loadTracks(withMediaType: .audio).first), second = try #require(film.addMutableTrack(withMediaType: .audio, copySettingsFrom: first))
        try second.insertTimeRange(CMTimeRange(start: .zero, duration: film.duration), of: first, at: .zero, copySampleData: false)
        #expect(try await Encoder.sounds(in: film).map(\.tracks) == [[0, 1]])
        first.isEnabled = false
        #expect(try await Encoder.sounds(in: film).map(\.tracks) == [[1], [0]])
        second.languageCode = "fra"
        #expect(try await Encoder.sounds(in: film).map(\.label) == ["French", "Sound 1"])
        try film.writeHeader(to: source, fileType: .mov, options: .addMovieHeaderToDestination)

        // Every sound has a file of its own, as long as the film, and the video has none.
        let ready = try await Studio().prepare(Original(source), title: "Two languages", into: folder), opener = Opener(master: ready.master)
        #expect(ready.details.renditions.allSatisfy { !$0.codecs.contains("mp4a") } && ready.details.sounds.map(\.language) == ["fr", "und"])
        for (n, sound) in ready.details.sounds.enumerated() {
            let r = sound.rendition, stored = try Data(contentsOf: folder.appending(path: r.file)), back = folder.appending(path: "back-\(n).mp4")
            #expect(r.codecs == "mp4a.40.2" && r.width == 0)
            var file = r.header
            for (i, p) in r.pieces.enumerated() { file += opener.piece(stored[p.offset..<(p.offset + p.length)], rendition: ready.details.renditions.count + n, piece: i) }
            try file.write(to: back)
            let asset = AVURLAsset(url: back)
            let (tracks, length) = (try await asset.loadTracks(withMediaType: .audio), try await asset.load(.duration).seconds)
            #expect(tracks.count == 1 && abs(length - 2) < 0.1)
        }
    }

    /// tracks.mp4 has two languages, captions in both and two chapters, as ffmpeg writes them.
    @Test func captionsAndChaptersComeAlong() async throws {
        let film = try await Original(URL(filePath: #filePath).deletingLastPathComponent().appending(path: "tracks.mp4"))
        #expect(film.sounds.map(\.label) == ["French", "English"])
        #expect(film.captions.map(\.label) == ["French", "English"] && film.captions.map(\.language) == ["fr", "en"])
        #expect(film.captions.first?.vtt == "WEBVTT\n\n00:00:01.000 --> 00:00:03.000\nBonjour &amp; voilà\n\n00:00:05.000 --> 00:00:06.500\nSur deux\nlignes\n")
        #expect(film.chapters == [Chapter(time: 0, title: "The beginning"), Chapter(time: 4, title: "The end")])
    }

    /// tracks.mkv has the same in it, and Apple's frameworks can't open it themselves.
    @Test func anMKVOpensToo() async throws {
        let file = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "tracks.mkv"), folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        await #expect(throws: EncodeError.notAFilm) { try await Encoder.inspect(file) }
        let film = try await Original(file)
        #expect(film.sounds.map(\.label) == ["French", "English"] && film.captions.map(\.label) == ["French", "English (forced)"])
        #expect(film.chapters.map(\.title) == ["The beginning", "The end"] && film.missing.isEmpty)
        let ready = try await Studio().prepare(film, title: "From an MKV", into: folder)
        #expect(ready.details.sounds.count == 2 && abs(ready.details.duration - 8) < 0.1)
        #expect(ready.details.renditions.allSatisfy { abs($0.pieces.reduce(0) { $0 + $1.duration } - 8) < 0.1 })
        film.close()
        #expect(!FileManager.default.fileExists(atPath: film.film.path) && FileManager.default.fileExists(atPath: file.path))
    }

    /// The film's own picture comes back untouched, and the smaller version is cut at the same moments.
    @Test func aFilmKeepsItsPictureAndGrows() async throws {
        let source = try await clip(seconds: 13, width: 1280, height: 720), folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: folder) }
        let original = try await Original(source)
        #expect(original.way == .keep && !original.isForNewDevices)
        let ready = try await Studio().prepare(original, title: "As it is", keeps: true, into: folder), own = ready.details.renditions[0]
        #expect(ready.details.renditions.count == 1 && own.original == true && own.number == 0 && own.codecs.hasPrefix("avc1.") && !own.codecs.contains("mp4a"))
        #expect(ready.details.sounds.map(\.rendition.number) == [1])
        #expect(abs(own.pieces.reduce(0) { $0 + $1.duration } - 13) < 0.1)
        #expect(ready.details.growing == (try !original.beside().isEmpty))

        func film(_ r: Rendition) throws -> URL {
            let stored = try Data(contentsOf: folder.appending(path: r.file)), opener = Opener(master: ready.master)
            var film = r.header
            for (i, p) in r.pieces.enumerated() { film += opener.piece(stored[p.offset..<(p.offset + p.length)], rendition: r.number!, piece: i) }
            let file = folder.appending(path: r.file + ".mp4")
            try film.write(to: file)
            return file
        }
        func pictures(_ film: URL) async throws -> [(time: Double, data: Data)] {
            let asset = AVURLAsset(url: film), reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: try await asset.loadTracks(withMediaType: .video)[0], outputSettings: nil)
            reader.add(output)
            reader.startReading()
            var found: [(time: Double, data: Data)] = []
            while let sample = output.copyNextSampleBuffer() { if let data = try sample.dataBuffer?.dataBytes() { found.append((sample.presentationTimeStamp.seconds, data)) } }
            return found
        }
        let (before, after) = (try await pictures(source), try await pictures(film(own)))
        #expect(before.count == after.count && zip(before, after).allSatisfy { abs($0.time - $1.time) < 0.002 && $0.data == $1.data })

        let secrets = ShortMemory(), library = try Library(folder: folder.appending(path: "library"), secrets: secrets)
        try await library.grows(ready, original, folder) { more in
            #expect(more.map(\.number) == more.indices.map { $0 + 2 })
            for r in more {
                #expect(r.pieces.count == own.pieces.count && zip(r.pieces, own.pieces).allSatisfy { abs($0.duration - $1.duration) < 0.04 }, "\(r.pieces) \(own.pieces)")
                let info = try await Encoder.inspect(film(r))
                #expect(!info.hasAudio && abs(info.duration - 13) < 0.1)
            }
        }
    }

    @Test func aSilentFilmWorks() async throws {
        let source = try await clip(seconds: 3, sound: false)
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: folder) }
        let ready = try await Studio().prepare(Original(source), title: "Silent", named: true, into: folder)
        #expect(ready.slug.hasPrefix("silent-"))
        #expect(ready.details.renditions[0].codecs.contains("mp4a") == false)
    }

    @Test func aPictureMakesABetterCoverThanATitleCard() throws {
        func picture(_ draw: (CGContext) -> Void) -> CGImage {
            let c = CGContext(data: nil, width: 96, height: 54, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            c.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            c.fill(CGRect(x: 0, y: 0, width: 96, height: 54))
            draw(c)
            return c.makeImage()!
        }
        let black = picture { _ in }
        let titles = picture { c in
            c.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            c.fill(CGRect(x: 30, y: 25, width: 36, height: 5))
        }
        let scene = picture { c in
            for x in 0..<96 {
                c.setFillColor(CGColor(red: Double(x) / 96, green: 0.4, blue: 0.25, alpha: 1))
                c.fill(CGRect(x: x, y: 4, width: 1, height: 46))
            }
        }
        #expect(try Studio.appeal(scene) > Studio.appeal(titles) && Studio.appeal(titles) > Studio.appeal(black))
    }

    @Test func aBrokenFileIsReportedPlainly() async throws {
        let file = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).mp4")
        try Data("not a film".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        await #expect(throws: EncodeError.notAFilm) { try await Encoder.inspect(file) }
    }
}

@Suite struct EngineTests {
    /// Encryption is Apple's here. It has to give what every other system gives, see engine/tests/swift.json.
    @Test func locksLikeEveryOtherSystem() throws {
        struct Made: Decodable { var master: Data, text: Data, piece: Data, signed: String }
        let made = try JSONDecoder().decode(Made.self, from: Data(contentsOf: URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../engine/tests/swift.json")))
        #expect(try Engine.bytes("sealPiece", ["master": made.master, "rendition": 2, "piece": 300], made.text) == made.piece)
        let storage = Storage(endpoint: URL(string: "https://s3.example.com/base")!, region: "eu-west-1", bucket: "films", accessKey: "AK", secretKey: "s/e+c", sessionToken: "tok",
                              publicBase: URL(string: "https://x.test")!)
        struct Signed: Decodable { var headers: [String: String] }
        let signed: Signed = try Engine.ask("sign", ["storage": storage, "method": "POST", "key": "été.files/a b.bin", "query": ["uploads": "", "a": "b/c"],
                                                     "headers": ["cache-control": "no-cache"], "now": 1_798_099_200], made.text)
        #expect(signed.headers["authorization"] == made.signed)
    }

    @Test func troubleIsReadable() throws {
        #expect(throws: EngineError(code: "badKey", message: "The key has the wrong length.")) { try Engine.bytes("sealPiece", ["master": Data([1]), "rendition": 0, "piece": 0]) }
        #expect(throws: EngineError.self) { try Engine.bytes("nothing like this") }
        #expect(try Storage.trouble(404, Data("<Error><Code>NoSuchBucket</Code></Error>".utf8)).localizedDescription == "The bucket does not exist.")
        #expect(Relay.Failure(status: 401, code: "key").localizedDescription == "The relay did not accept this key.")
    }

    @Test func notesAndVersionsGoThrough() throws {
        let notes = Note.parse("0:14.28  The title is “too” small\n— Anna")
        #expect(notes.map(\.time) == [14.28] && notes[0].author == "Anna")
        #expect(try Note.csv(notes, rate: 25).hasSuffix("01:00:14:07,14.28,\"The title is “too” small\",\"Anna\"\n"))
        #expect(try Note.resolve(notes, title: "Cut 4", rate: 25).hasPrefix("TITLE: Cut 4\r\n"))
        #expect(Version.isNewer("0.10", than: "0.9") && !Version.isNewer("0.9", than: "0.9"))
        #expect(FilmInfo(duration: 60, width: 1920, height: 800, frameRate: 24, hasAudio: true).size == 1080)
    }

    @Test func manyCanAskAtTheSameTime() async throws {
        let master = try Studio.newKey(), data = Data(repeating: 7, count: 1_000_000)
        try await withThrowingTaskGroup(of: Data.self) { group in
            for piece in 0..<64 { group.addTask { try Engine.bytes("sealPiece", ["master": master, "rendition": 0, "piece": piece % 8], data) } }
            var seen = Set<Data>()
            for try await sealed in group { seen.insert(sealed) }
            #expect(seen.count == 8)
        }
    }
}
