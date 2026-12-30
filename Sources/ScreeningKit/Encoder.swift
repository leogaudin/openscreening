@preconcurrency import AVFoundation
import Synchronization
import UniformTypeIdentifiers

/// Which qualities a film gets: up to 1080p, or up to 4K.
public enum Ladder: Sendable {
    case standard, ultra

    /// One quality to make.
    struct Output: Decodable { var size: Int, width: Int, height: Int, bitrate: Int }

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

    /// Every piece is locked with the film's key before it reaches the disk.
    func encode(_ url: URL, sounds: [Mix], into folder: URL, master: Data, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> (renditions: [Rendition], sounds: [Sound]) {
        let info = try await Self.inspect(url)
        let asset = AVURLAsset(url: url)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: asset)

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

        let heard = sounds.map { sound in
            let mix = AVAssetReaderAudioMixOutput(
                audioTracks: sound.tracks.map { audioTracks[$0] },
                audioSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                    AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ])
            reader.add(mix)
            return mix
        }

        // One sound goes into every quality. With several, each has a file of its own, and the qualities have none.
        let isInside = sounds.count == 1
        let pictures = try ladder.outputs(for: info).enumerated().map { index, output in
            try Output("\(output.size).bin", picture: (output, info.frameRate), sound: isInside, index: index, into: folder, pieceLength: pieceLength, master: master)
        }
        let alone = try (isInside ? [] : sounds).indices.map { index in
            try Output("sound-\(index + 1).bin", picture: nil, sound: true, index: pictures.count + index, into: folder, pieceLength: pieceLength, master: master)
        }
        let outputs = pictures + alone

        guard reader.startReading() else { throw EncodeError.failed(reader.error?.localizedDescription ?? "") }
        for o in outputs { try o.start() }

        let source = Source(reader: reader, length: try await asset.load(.duration), frame: composition.frameDuration)
        // The readers are only used by the task that gets them.
        nonisolated(unsafe) let (picture, tones) = (video, heard)
        // No task group: it would wait for a reader that is stuck, and nothing wakes that one up.
        let (ends, end) = AsyncThrowingStream<Void, any Error>.makeStream()
        func run(_ work: @escaping @Sendable () async throws -> Void) -> Task<Void, Never> {
            Task(executorPreference: Lane()) {
                do { end.yield(try await work()) } catch { end.finish(throwing: error) }
            }
        }
        var tasks = [run { try await source.pump(.video, from: picture, to: pictures) { progress(min(1, $0 / max(info.duration, 0.001))) } }]
        for index in tones.indices {
            tasks.append(run { try await source.pump(.audio, from: tones[index], to: isInside ? pictures : [alone[index]]) { _ in } })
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
        if reader.status == .failed { throw EncodeError.failed(reader.error?.localizedDescription ?? "") }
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
    let frame: CMTime
    /// When the last sample came. This clock stops while the Mac sleeps.
    private let moved = Mutex(SuspendingClock.now)

    init(reader: AVAssetReader, length: CMTime, frame: CMTime) { (self.reader, self.length, self.frame) = (reader, length, frame) }

    /// Comes back when no sample came for so long. Apple's reader can wait forever, for example for a sound that it doesn't understand.
    func wait(_ patience: Duration) async throws {
        while moved.withLock({ $0.duration(to: .now) }) < patience { try await Task.sleep(for: .seconds(1)) }
    }

    /// `at` hears about 500 steps at most, and not every frame.
    func pump(_ kind: Kind, from: AVAssetReaderOutput, to outputs: [Output], at: @escaping (Double) -> Void) async throws {
        var last: CMSampleBuffer?, told = -1.0
        while let sample = try from.copyNextSampleBuffer() ?? filler(kind, after: last) {
            try Task.checkCancellation()
            moved.withLock { $0 = .now }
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
            let time = sample.presentationTimeStamp.seconds
            if time - told >= max(0.1, length.seconds / 500) { (told, _) = (time, at(time)) }
            last = sample
        }
        for o in outputs { (kind == .video ? o.video : o.audio)!.markAsFinished() }
    }

    /// What comes after the end of a track that is shorter than the film.
    private func filler(_ kind: Kind, after last: CMSampleBuffer?) throws -> CMSampleBuffer? {
        guard reader.status != .failed else { return nil }
        if kind == .video {
            guard let last else { return nil }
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

/// One file: a quality of the film, or one of its sounds.
private final class Output: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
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

        video = picture.map { output, frameRate in
            AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: output.width, AVVideoHeightKey: output.height,
                AVVideoScalingModeKey: AVVideoScalingModeResize,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: output.bitrate,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                    AVVideoMaxKeyFrameIntervalDurationKey: pieceLength / 2,
                    AVVideoExpectedSourceFrameRateKey: max(1, Int(frameRate.rounded())),
                    AVVideoAllowFrameReorderingKey: true,
                ],
            ])
        }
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

    func start() throws {
        guard writer.startWriting() else { throw EncodeError.failed(writer.error?.localizedDescription ?? "") }
        writer.startSession(atSourceTime: .zero)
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
        return try Engine.ask("rendition", ["file": file.lastPathComponent, "width": size.width, "height": size.height, "audio": audio != nil, "pieces": pieces], header)
    }
}
