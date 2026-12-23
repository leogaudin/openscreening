@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import ScreeningKit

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

@Suite(.serialized, .timeLimit(.minutes(2))) struct FilmTests {
    @Test func aConvertedFilmOpensAgainAndHidesEverything() async throws {
        let source = try await clip(seconds: 9)
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: folder) }
        let ready = try await Studio().prepare(source, title: "My secret title", captions: [Captions(label: "English", language: "en", vtt: "WEBVTT\n\nsecret words")], into: folder)

        let r = try #require(ready.details.renditions.first)
        #expect(ready.details.renditions.count == 1 && r.width == 640 && r.height == 360)
        #expect(r.codecs.hasPrefix("avc1.64") && r.codecs.hasSuffix("mp4a.40.2"))
        #expect(abs(r.pieces.reduce(0) { $0 + $1.duration } - 9) < 0.1)
        #expect(r.pieces.count >= 3 && r.pieces.allSatisfy { $0.duration > 0 })

        // Nothing in the stored bytes looks like video.
        let stored = try Data(contentsOf: folder.appending(path: r.file))
        for name in ["ftyp", "moov", "moof", "mdat", "avc1"] { #expect(stored.range(of: Data(name.utf8)) == nil, "\(name)") }

        // Decrypted and joined, the pieces are a normal film again.
        var film = r.header
        for (i, p) in r.pieces.enumerated() { film += try ready.vault.openPiece(stored[p.offset..<(p.offset + p.length)], rendition: 0, piece: i) }
        let back = folder.appending(path: "back.mp4")
        try film.write(to: back)
        let info = try await Encoder.inspect(back)
        #expect(info.width == 640 && info.hasAudio && abs(info.duration - 9) < 0.2)

        for access in [Access.link, .password("a good password")] {
            let (html, fragment) = try Studio.page(ready, access: access)
            let text = String(decoding: html, as: UTF8.self)
            #expect(!text.contains("secret"))
            #expect(!text.contains(ready.vault.master.base64EncodedString()) && !text.contains(ready.vault.master.base64URL))
            #expect((fragment != nil) == (access == .link))
        }
        #expect(!ready.slug.contains("secret"))
        #expect(String(decoding: try Studio.page(ready, access: .open).html, as: UTF8.self).contains("<title>My secret title</title>"))
        var odd = ready
        odd.details.title = "100 %FILM% <b>"
        let page = String(decoding: try Studio.page(odd, access: .open).html, as: UTF8.self)
        #expect(page.contains("<title>100 %FILM% &lt;b&gt;</title>"))
    }

    /// Browsers stop where either of them ends: a last piece without sound never played, and the film never counted as finished.
    @Test(arguments: [(9, 0..<7), (5, 0..<8), (9, 3..<9), (8, 0..<8), (8, 0..<4), (4, 0..<8)]) func everyPieceHasPictureAndSound(seconds: Int, tones: Range<Int>) async throws {
        let source = try await clip(seconds: Double(seconds), tones: tones), folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: folder) }
        let ready = try await Studio().prepare(source, title: "Odd sound", into: folder), r = ready.details.renditions[0]
        let stored = try Data(contentsOf: folder.appending(path: r.file))
        var film = r.header
        for (i, p) in r.pieces.enumerated() {
            let piece = try ready.vault.openPiece(stored[p.offset..<(p.offset + p.length)], rendition: 0, piece: i)
            #expect(piece.ranges(of: Data("traf".utf8)).count == 2, "piece \(i) of \(r.pieces.count), \(p.duration) s")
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

    @Test func aSilentFilmWorks() async throws {
        let source = try await clip(seconds: 3, sound: false)
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: source); try? FileManager.default.removeItem(at: folder) }
        let ready = try await Studio().prepare(source, title: "Silent", named: true, into: folder)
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
        #expect(Studio.appeal(scene) > Studio.appeal(titles) && Studio.appeal(titles) > Studio.appeal(black))
    }

    @Test func aFilmKeepsItsOwnSizeAndIsNeverEnlarged() {
        let sizes = { (ladder: Ladder, w: Int, h: Int) in ladder.fitting(Ladder.size(width: w, height: h)).map(\.size) }
        #expect(sizes(.standard, 3840, 2160) == [360, 720, 1080])
        #expect(sizes(.ultra, 3840, 2160) == [360, 720, 1080, 2160])
        // Wide screen, 4:3 and phone films fill the same frame as 1920 × 1080.
        #expect(sizes(.standard, 1920, 800) == [360, 720, 1080])
        #expect(sizes(.standard, 1440, 1080) == [360, 720, 1080])
        #expect(sizes(.standard, 1080, 1920) == [360, 720, 1080])
        // In-between sizes stay as they are, without a near copy below.
        #expect(sizes(.standard, 1280, 800) == [360, 800])
        #expect(sizes(.ultra, 2560, 1440) == [360, 720, 1080, 1440])
        #expect(sizes(.standard, 320, 240) == [240])
    }

    @Test func aBrokenFileIsReportedPlainly() async throws {
        let file = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).mp4")
        try Data("not a film".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        await #expect(throws: EncodeError.notAFilm) { try await Encoder.inspect(file) }
    }

    @Test func aSmallerPictureGetsFewerBits() {
        let film = { (w: Int, h: Int) in Ladder.standard.bytes(for: FilmInfo(duration: 60, width: w, height: h, frameRate: 24, hasAudio: true)) }
        #expect(film(1920, 1080) == 11_800_000 * 60 / 8)
        #expect(film(1920, 800) < film(1920, 1080))
        #expect(film(640, 360) == 800_000 * 60 / 8)
    }
}

@Suite struct LibraryTests {
    @Test func remembersFilmsButKeepsKeysOutOfTheFile() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString), secrets = ShortMemory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let vault = try Vault()
        let details = Details(title: "A", by: "", note: "", duration: 1, width: 16, height: 9, frameRate: 25, asksForNotes: true, poster: Data([1]), captions: [], renditions: [])
        let film = try Library(folder: folder, secrets: secrets).add(Prepared(slug: "a-1", folder: folder, vault: vault, details: details), access: .link, page: URL(string: "https://x.test/a-1")!)
        let again = try Library(folder: folder, secrets: secrets)
        #expect(again.films == [film])
        #expect(again.link(film).absoluteString == "https://x.test/a-1#" + vault.master.base64URL)
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(!text.contains(vault.master.base64EncodedString()) && !text.contains(vault.master.base64URL))
        }
    }

    @Test func refusesADamagedListInsteadOfEmptyingIt() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("[{".utf8).write(to: folder.appending(path: "library.json"))
        #expect(throws: (any Error).self) { try Library(folder: folder, secrets: ShortMemory()) }
    }
}
