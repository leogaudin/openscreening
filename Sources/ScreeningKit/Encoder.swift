@preconcurrency import AVFoundation
import Synchronization
import UniformTypeIdentifiers

/// Which qualities a film gets: up to 1080p, or up to 4K.
public enum Ladder: Sendable {
    case standard, ultra

    /// One quality to make.
    struct Output: Decodable {
        var size: Int, width: Int, height: Int, bitrate: Int

        func settings(frameRate: Double, pieceLength: Double) -> [String: Any] {
            [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width, AVVideoHeightKey: height,
                AVVideoScalingModeKey: AVVideoScalingModeResize,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: bitrate,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                    AVVideoMaxKeyFrameIntervalDurationKey: pieceLength / 2,
                    AVVideoExpectedSourceFrameRateKey: max(1, Int(frameRate.rounded())),
                    AVVideoAllowFrameReorderingKey: true,
                ] as [String: Any],
            ]
        }
    }

    func outputs(for film: FilmInfo) throws -> [Output] { try Engine.ask("outputs", ["film": film, "ultra": self == .ultra]) }

    /// About how much storage a film takes.
    public func bytes(for film: FilmInfo) -> Int { (try? Engine.ask("bytes", ["film": film, "ultra": self == .ultra])) ?? 0 }
}

public enum EncodeError: LocalizedError, Equatable {
    case notAFilm
    case noVideo
    case unknown(String)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .notAFilm: "This file could not be opened as a film."
        case .noVideo: "This file has no video."
        case .unknown(let kind): "This Mac can't read this kind of picture (\(kind))."
        case .failed(let why): "The film could not be converted. \(why)"
        }
    }
}

public struct FilmInfo: Encodable, Sendable {
    public var duration: Double
    public var width: Int
    public var height: Int
    public var frameRate: Double
    public var hasAudio: Bool

    /// The height of the 16:9 frame that the film fills: 1920 × 800 is a 1080 film.
    public var size: Int { (try? Engine.ask("frameSize", ["width": width, "height": height])) ?? height }
}

/// Reads the film once and writes every quality at the same time, on the Mac's video hardware.
public struct Encoder: Sendable {
    public var ladder: Ladder
    public var pieceLength: Double
    /// After this time without any progress there will be none.
    public var patience: Duration

    public init(ladder: Ladder = .standard, pieceLength: Double = 4, patience: Duration = .seconds(120)) {
        self.ladder = ladder
        self.pieceLength = pieceLength
        self.patience = patience
    }

    public static func inspect(_ url: URL) async throws -> FilmInfo {
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video) else { throw EncodeError.notAFilm }
        guard let track = tracks.first else { throw EncodeError.noVideo }
        let (size, turn, rate, canRead, formats) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate, .isDecodable, .formatDescriptions)
        guard canRead else { throw EncodeError.unknown(formats.first?.mediaSubType == .init(rawValue: kCMVideoCodecType_AV1) ? "AV1" : formats.first.map { "\($0.mediaSubType)" } ?? "") }
        let shown = CGRect(origin: .zero, size: size).applying(turn)
        return FilmInfo(
            duration: try await asset.load(.duration).seconds,
            width: Int(shown.width.rounded()), height: Int(shown.height.rounded()),
            frameRate: Double(rate),
            hasAudio: try await !asset.loadTracks(withMediaType: .audio).isEmpty)
    }

    /// What the engine has to know about a picture to decide what happens to it.
    struct Picture: Sendable {
        enum Codec: String { case h264, hevc, other }
        var codec: Codec
        var bitrate: Int
        var isHDR: Bool
    }

    static func picture(of film: URL, _ info: FilmInfo) async throws -> (Picture, Original.Way) {
        guard let track = try await AVURLAsset(url: film).loadTracks(withMediaType: .video).first else { throw EncodeError.noVideo }
        let (formats, turn, rate, segments) = try await track.load(.formatDescriptions, .preferredTransform, .estimatedDataRate, .segments)
        func about(_ key: CFString) -> Any? { formats.first.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: key) } }
        let boxes = about(kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any] ?? [:]
        // Some Dolby Vision has colours that only Dolby's own decoders know.
        let dolby = boxes["dvcC"] as? Data, isOdd = dolby.map { $0.count > 4 && $0[$0.startIndex + 4] >> 4 == 0 } ?? false
        let codec: Picture.Codec = switch formats.first?.mediaSubType {
        case .h264: .h264
        case .hevc where !isOdd, .init(rawValue: "hev1".utf8.reduce(0) { $0 << 8 | FourCharCode($1) }) where !isOdd: .hevc
        default: .other
        }
        let shape = about(kCMFormatDescriptionExtension_PixelAspectRatio) as? [String: Int] ?? [:]
        let isSquare = shape[kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing as String] == shape[kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing as String]
        let curve = about(kCMFormatDescriptionExtension_TransferFunction) as? String
        let isHDR = curve == kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String || curve == kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String
        let picture = Picture(codec: codec, bitrate: Int(rate), isHDR: isHDR)
        // A film whose picture changes halfway has several of these.
        // One whose track was cut or moved does not start with what is in the file.
        let isWhole = segments.count == 1 && segments[0].timeMapping.target.start == .zero && !segments[0].isEmpty
        let isPlain = isSquare && turn.isIdentity && formats.count == 1 && isWhole && rate > 0
        let box = boxes[codec == .h264 ? "avcC" : "hvcC"] as? Data ?? Data()
        return (picture, try Engine.ask("way", ["film": info, "codec": codec.rawValue, "isPlain": isPlain, "bitrate": picture.bitrate], box))
    }

    typealias Made = (renditions: [Rendition], sounds: [Sound])

    /// Cuts and locks the film's own picture without converting it. Nothing if it has too few whole pictures to start at.
    func keep(_ original: Original, into folder: URL, master: Data, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> Made? {
        let asset = AVURLAsset(url: original.film), info = original.info
        guard let track = try await asset.loadTracks(withMediaType: .video).first, let format = try await track.load(.formatDescriptions).first else { throw EncodeError.noVideo }
        let reader = try AVAssetReader(asset: asset), video = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        video.alwaysCopiesSampleData = false
        reader.add(video)
        let heard = try await listen(reader, asset, original.sounds)
        let picture = try Copy(into: folder.appending(path: "original.bin"), AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format),
                               size: (info.width, info.height), number: 0, isHDR: original.isHDR, ends: nil, pieceLength: pieceLength, master: master)
        let alone = try original.sounds.indices.map { try Output("sound-\($0 + 1).bin", picture: nil, sound: true, index: $0 + 1, into: folder, pieceLength: pieceLength, master: master) }
        // Without a length for its pictures: after the last one there is nothing to add.
        let source = Source(reader: reader, length: try await asset.load(.duration), frame: nil)
        nonisolated(unsafe) let (own, tones) = (video, heard)
        // Sound takes longer than a picture that stays as it is: the slowest of them says how far it is.
        let shares = Mutex([Double](repeating: 0, count: 1 + alone.count)), length = max(info.duration, 0.001)
        let tell: @Sendable (Int, Double) -> Void = { index, time in
            progress(shares.withLock {
                $0[index] = min(1, time / length)
                return $0.min() ?? 0
            })
        }
        var work: [@Sendable () async throws -> Void] = [{ try await source.pump(.video, from: own, to: [picture]) { tell(0, $0) } }]
        for index in tones.indices { work.append { try await source.pump(.audio, from: tones[index], to: [alone[index]], isAlone: true) { tell(index + 1, $0) } } }
        try await run(source, [picture] + alone, work)
        let made = try await picture.finish()
        var done: [Rendition] = []
        for o in alone { done.append(try await o.finish()) }
        // Must match LONGEST in original.rs.
        guard made.pieces.allSatisfy({ $0.duration <= 20 }) else { return nil }
        return ([made], zip(original.sounds, done).map { Sound(label: $0.label, language: $0.language, rendition: $1) })
    }

    /// Makes qualities that join a film with its own picture, whose `pieces` say where they are cut. `first` is the number of the first file.
    func grow(_ url: URL, _ outputs: [Ladder.Output], like pieces: [Rendition.Piece], first: Int, into folder: URL, master: Data,
              progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> [Rendition] {
        let info = try await Self.inspect(url), asset = AVURLAsset(url: url), reader = try AVAssetReader(asset: asset), (video, frame) = try await watch(reader, asset)
        let ends = pieces.dropLast().reduce(into: [Double]()) { $0.append(($0.last ?? 0) + $1.duration) }
        let pictures = try outputs.enumerated().map { index, output in
            try Copy(into: folder.appending(path: "\(output.size).bin"), AVAssetWriterInput(mediaType: .video, outputSettings: output.settings(frameRate: info.frameRate, pieceLength: pieceLength)),
                     size: (output.width, output.height), number: first + index, isHDR: false, ends: ends, pieceLength: pieceLength, master: master)
        }
        let source = Source(reader: reader, length: try await asset.load(.duration), frame: frame)
        nonisolated(unsafe) let picture = video
        try await run(source, pictures, [{ try await source.pump(.video, from: picture, to: pictures, cuts: ends) { progress(min(1, $0 / max(info.duration, 0.001))) } }])
        var done: [Rendition] = []
        for p in pictures { done.append(try await p.finish()) }
        return done
    }

    private func watch(_ reader: AVAssetReader, _ asset: AVAsset) async throws -> (AVAssetReaderVideoCompositionOutput, frame: CMTime) {
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        // The composition turns phone footage upright and brings HDR and wide colour to what every browser shows.
        let composition = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: asset)
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        let video = AVAssetReaderVideoCompositionOutput(
            videoTracks: videoTracks,
            videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        video.videoComposition = composition
        video.alwaysCopiesSampleData = false
        reader.add(video)
        return (video, composition.frameDuration)
    }

    private func listen(_ reader: AVAssetReader, _ asset: AVAsset, _ sounds: [Mix]) async throws -> [AVAssetReaderAudioMixOutput] {
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        return sounds.map { sound in
            let mix = AVAssetReaderAudioMixOutput(
                audioTracks: sound.tracks.map { tracks[$0] },
                audioSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                    AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ])
            reader.add(mix)
            return mix
        }
    }

    /// Reads the film until each of the tasks is done.
    private func run(_ source: Source, _ outputs: [any Sink], _ work: [@Sendable () async throws -> Void]) async throws {
        guard source.reader.startReading() else { throw EncodeError.failed(source.reader.error?.localizedDescription ?? "") }
        for o in outputs { try o.start() }
        // No task group: it would wait for a reader that is stuck, and nothing wakes that one up.
        let (ends, end) = AsyncThrowingStream<Void, any Error>.makeStream()
        let tasks = work.map { work in
            Task(executorPreference: Lane()) {
                do { end.yield(try await work()) } catch { end.finish(throwing: error) }
            }
        }
        let watch = Task {
            guard (try? await source.wait(patience)) != nil else { return }
            end.finish(throwing: EncodeError.failed("macOS got stuck while reading it."))
        }
        defer { for task in tasks + [watch] { task.cancel() } }
        var left = tasks.count
        for try await _ in ends {
            left -= 1
            if left == 0 { break }
        }
        try Task.checkCancellation()
        if source.reader.status == .failed { throw EncodeError.failed(source.reader.error?.localizedDescription ?? "") }
    }

    /// Every piece is locked with the film's key before it reaches the disk.
    func encode(_ url: URL, sounds: [Mix], into folder: URL, master: Data, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> Made {
        let info = try await Self.inspect(url)
        let asset = AVURLAsset(url: url)
        let reader = try AVAssetReader(asset: asset), (video, frame) = try await watch(reader, asset)
        let heard = try await listen(reader, asset, sounds)

        // One sound goes into every quality. With several, each has a file of its own, and the qualities have none.
        let isInside = sounds.count == 1
        let pictures = try ladder.outputs(for: info).enumerated().map { index, output in
            try Output("\(output.size).bin", picture: (output, info.frameRate), sound: isInside, index: index, into: folder, pieceLength: pieceLength, master: master)
        }
        let alone = try (isInside ? [] : sounds).indices.map { index in
            try Output("sound-\(index + 1).bin", picture: nil, sound: true, index: pictures.count + index, into: folder, pieceLength: pieceLength, master: master)
        }
        let outputs = pictures + alone

        let source = Source(reader: reader, length: try await asset.load(.duration), frame: frame)
        // The readers are only used by the task that gets them.
        nonisolated(unsafe) let (picture, tones) = (video, heard)
        var work: [@Sendable () async throws -> Void] = [{ try await source.pump(.video, from: picture, to: pictures) { progress(min(1, $0 / max(info.duration, 0.001))) } }]
        for index in tones.indices {
            work.append { try await source.pump(.audio, from: tones[index], to: isInside ? pictures : [alone[index]], isAlone: !isInside) { _ in } }
        }
        try await run(source, outputs, work)
        var done: [Rendition] = []
        for o in outputs { done.append(try await o.finish()) }
        return (Array(done.prefix(pictures.count)), zip(alone.isEmpty ? [] : sounds, done.dropFirst(pictures.count)).map { Sound(label: $0.label, language: $0.language, rendition: $1) })
    }
}

/// A thread for one reader. Reading a sample can wait for the other readers, and Swift's own threads are as few as the Mac's
/// cores: with several sounds, all of them would wait, and no one would be left to go on.
private final class Lane: TaskExecutor {
    private let queue = DispatchQueue(label: "org.leogaudin.openscreening.reader", qos: .userInitiated)

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}

/// Hands each decoded frame to every output, waiting until all of them have room. Picture and sound both go on until the film
/// is over, with the last picture or with silence: a browser stops where one of them ends, and never finishes the film.
private final class Source: @unchecked Sendable {
    enum Kind { case video, audio }
    let reader: AVAssetReader
    let length: CMTime
    let frame: CMTime?
    /// When the last sample came. This clock stops while the Mac sleeps.
    private let moved = Mutex(SuspendingClock.now)

    init(reader: AVAssetReader, length: CMTime, frame: CMTime?) { (self.reader, self.length, self.frame) = (reader, length, frame) }

    /// Comes back when no sample came for so long. Apple's reader can wait forever, for example for a sound that it doesn't understand.
    func wait(_ patience: Duration) async throws {
        while moved.withLock({ $0.duration(to: .now) }) < patience { try await Task.sleep(for: .seconds(1)) }
    }

    /// `at` hears about 500 steps at most, and not every frame.
    /// At each of the `cuts`, a new piece has to start. `isAlone` is for a sound without a picture in its file.
    func pump(_ kind: Kind, from: AVAssetReaderOutput, to outputs: [any Sink], cuts: [Double] = [], isAlone: Bool = false, at: @escaping (Double) -> Void) async throws {
        var last: CMSampleBuffer?, told = -1.0, cuts = cuts[...]
        while let sample = try from.copyNextSampleBuffer() ?? filler(kind, after: last) {
            try Task.checkCancellation()
            moved.withLock { $0 = .now }
            last = sample
            guard let sample = try ready(sample, kind, isAlone) else { continue }
            let time = sample.presentationTimeStamp.seconds
            var isCut = false
            while let cut = cuts.first, time + 0.005 >= cut {
                cuts.removeFirst()
                isCut = true
            }
            if isCut { CMSetAttachment(sample, key: kCMSampleBufferAttachmentKey_ForceKeyFrame, value: kCFBooleanTrue, attachmentMode: kCMAttachmentMode_ShouldPropagate) }
            for o in outputs {
                let input = (kind == .video ? o.video : o.audio)!
                while !input.isReadyForMoreMediaData {
                    if o.writer.status == .failed { throw EncodeError.failed(o.writer.error?.localizedDescription ?? "") }
                    try await Task.sleep(for: .milliseconds(3))
                }
                guard input.append(sample) else {
                    throw EncodeError.failed(o.writer.error?.localizedDescription ?? "")
                }
            }
            if time - told >= max(0.1, length.seconds / 500) { (told, _) = (time, at(time)) }
        }
        for o in outputs { (kind == .video ? o.video : o.audio)!.markAsFinished() }
    }

    /// What Apple's encoder puts before a sound, without a word about it in the file. With a picture in it, that one waits as long.
    private static let lead = CMTime(value: 2112, timescale: 48_000)

    /// The sample at its time in the film. Nothing when all of it is before the start.
    private func ready(_ sample: CMSampleBuffer, _ kind: Kind, _ isAlone: Bool) throws -> CMSampleBuffer? {
        guard sample.numSamples > 0 else { return nil }
        var sample = sample, shift = CMTime.zero
        if isAlone {
            shift = Self.lead
            let early = Int(((Self.lead - sample.presentationTimeStamp).seconds * 48_000).rounded())
            guard early < sample.numSamples else { return nil }
            if early > 0 { sample = try CMSampleBuffer(copying: sample, forRange: early..<sample.numSamples) }
        } else if kind == .video, frame == nil {
            // A picture that is not decoded comes with the file's clock.
            shift = sample.presentationTimeStamp - sample.outputPresentationTimeStamp
        }
        guard shift != .zero else { return sample }
        let times = try sample.sampleTimingInfos().map { CMSampleTimingInfo(duration: $0.duration, presentationTimeStamp: $0.presentationTimeStamp - shift, decodeTimeStamp: $0.decodeTimeStamp.isValid ? $0.decodeTimeStamp - shift : .invalid) }
        return try CMSampleBuffer(copying: sample, withNewTiming: times)
    }

    /// What comes after the end of a track that is shorter than the film.
    private func filler(_ kind: Kind, after last: CMSampleBuffer?) throws -> CMSampleBuffer? {
        guard reader.status != .failed else { return nil }
        if kind == .video {
            guard let last, let frame else { return nil }
            let next = last.presentationTimeStamp + frame
            guard next + CMTimeMultiplyByRatio(frame, multiplier: 1, divisor: 2) < length else { return nil }
            return try CMSampleBuffer(copying: last, withNewTiming: [CMSampleTimingInfo(duration: frame, presentationTimeStamp: next, decodeTimeStamp: .invalid)])
        }
        let start = last.map { $0.presentationTimeStamp + $0.duration } ?? .zero
        let count = min(48_000, Int(((length - start).seconds * 48_000).rounded(.up)))
        guard count > 0 else { return nil }
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 2, interleaved: true)!
        let silence = try CMBlockBuffer(length: count * 4)
        try silence.fillDataBytes(with: 0)
        return try CMSampleBuffer(dataBuffer: silence, formatDescription: format.formatDescription, numSamples: count, presentationTimeStamp: start, packetDescriptions: [])
    }
}

/// Where samples go.
private protocol Sink: Sendable {
    var writer: AVAssetWriter { get }
    var video: AVAssetWriterInput? { get }
    var audio: AVAssetWriterInput? { get }
}

extension Sink {
    fileprivate func start() throws {
        guard writer.startWriting() else { throw EncodeError.failed(writer.error?.localizedDescription ?? "") }
        writer.startSession(atSourceTime: .zero)
    }
}

/// A picture that the engine cuts and locks: the film's own, or one that has to be cut like it. Apple's writer puts it in fragments.
private final class Copy: NSObject, AVAssetWriterDelegate, Sink, @unchecked Sendable {
    let writer = AVAssetWriter(contentType: .mpeg4Movie)
    let video: AVAssetWriterInput?
    let audio: AVAssetWriterInput? = nil
    private let splicer: Int
    private var failure: Error?

    init(into file: URL, _ input: AVAssetWriterInput, size: (width: Int, height: Int), number: Int, isHDR: Bool, ends: [Double]?, pieceLength: Double, master: Data) throws {
        splicer = try Engine.ask("splicer", ["file": file.path, "width": size.width, "height": size.height, "length": pieceLength, "number": number, "isHdr": isHDR, "ends": ends, "master": master])
        input.expectsMediaDataInRealTime = false
        video = input
        super.init()
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(seconds: 1, preferredTimescale: 600)
        writer.initialSegmentStartTime = .zero
        writer.add(input)
        writer.delegate = self
    }
    deinit { let _: Rendition?? = try? Engine.ask("spliced", ["splicer": splicer, "isWhole": false]) }

    func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData data: Data, segmentType: AVAssetSegmentType, segmentReport: AVAssetSegmentReport?) {
        guard failure == nil else { return }
        do { let _: Nothing? = try Engine.ask("splice", ["splicer": splicer], data) } catch { failure = error }
    }

    func finish() async throws -> Rendition {
        await writer.finishWriting()
        if let failure { throw failure }
        guard writer.status == .completed, let made: Rendition = try Engine.ask("spliced", ["splicer": splicer, "isWhole": true]) else {
            throw EncodeError.failed(writer.error?.localizedDescription ?? "No video came out.")
        }
        return made
    }
}

/// One file: a quality of the film, or one of its sounds.
private final class Output: NSObject, AVAssetWriterDelegate, Sink, @unchecked Sendable {
    let writer: AVAssetWriter
    let video: AVAssetWriterInput?
    let audio: AVAssetWriterInput?
    private let index: Int
    private let file: URL
    private let handle: FileHandle
    private let size: (width: Int, height: Int)
    private let master: Data
    private let pieceLength: Double
    private var pieces: [Rendition.Piece] = []
    private var piece = Data()
    private var duration = 0.0
    private var offset = 0
    private var header = Data()
    private var failure: Error?

    init(_ name: String, picture: (output: Ladder.Output, frameRate: Double)?, sound: Bool, index: Int, into folder: URL, pieceLength: Double, master: Data) throws {
        (self.index, self.pieceLength, self.master, file) = (index, pieceLength, master, folder.appending(path: name))
        size = picture.map { ($0.output.width, $0.output.height) } ?? (0, 0)
        FileManager.default.createFile(atPath: file.path, contents: nil)
        handle = try FileHandle(forWritingTo: file)
        writer = AVAssetWriter(contentType: .mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(seconds: pieceLength / 2, preferredTimescale: 600)
        writer.initialSegmentStartTime = .zero

        video = picture.map { AVAssetWriterInput(mediaType: .video, outputSettings: $0.settings(frameRate: $1, pieceLength: pieceLength)) }
        audio = !sound ? nil : AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 160_000,
        ])
        for input in [video, audio].compactMap(\.self) {
            input.expectsMediaDataInRealTime = false
            writer.add(input)
        }
        super.init()
        writer.delegate = self
    }

    func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData data: Data, segmentType: AVAssetSegmentType,
                     segmentReport: AVAssetSegmentReport?) {
        guard failure == nil else { return }
        if segmentType == .initialization {
            header = data
            return
        }
        // Encoded sound can be a few milliseconds longer than the film. A piece with nothing else would stop the player.
        let main = video == nil ? AVMediaType.audio : .video
        guard let duration = segmentReport?.trackReports.first(where: { $0.mediaType == main })?.duration.seconds, duration > 0 else { return }
        piece += data
        self.duration += duration
        // The first four pieces are half as long, so that a film starts soon. Must match Cutter in mp4.rs.
        if pieces.count < 4 || self.duration + 0.01 >= pieceLength { seal() }
    }

    private func seal() {
        do {
            let sealed = try Engine.bytes("sealPiece", ["master": master, "rendition": index, "piece": pieces.count], piece)
            try handle.write(contentsOf: sealed)
            pieces.append(.init(offset: offset, length: sealed.count, duration: duration))
            offset += sealed.count
            (piece, duration) = (Data(), 0)
        } catch {
            failure = error
        }
    }

    func finish() async throws -> Rendition {
        await writer.finishWriting()
        if failure == nil, !piece.isEmpty { seal() }
        try handle.close()
        if let failure { throw failure }
        guard writer.status == .completed, !pieces.isEmpty, !header.isEmpty else {
            throw EncodeError.failed(writer.error?.localizedDescription ?? "No video came out.")
        }
        var made: Rendition = try Engine.ask("rendition", ["file": file.lastPathComponent, "width": size.width, "height": size.height, "audio": audio != nil, "pieces": pieces], header)
        made.number = index
        return made
    }
}
