@preconcurrency import AVFoundation
import UniformTypeIdentifiers

/// One quality of the film: a single file, and where each piece of a few seconds sits in it.
public struct Rendition: Codable, Sendable, Equatable {
    public struct Piece: Codable, Sendable, Equatable {
        public var offset: Int
        public var length: Int
        /// Seconds.
        public var duration: Double
    }

    public var file: String
    public var width: Int
    public var height: Int
    public var codecs: String
    /// Bits per second: the highest piece, and the average.
    public var peak: Int
    public var average: Int
    /// The start of the MP4 file. Players need it before any piece, so it travels with the details.
    public var header: Data
    public var pieces: [Piece]
}

public struct Ladder: Sendable {
    public struct Step: Sendable {
        public var shortSide: Int
        public var bitrate: Int
    }

    public var steps: [Step]

    public static let standard = Ladder(steps: [
        Step(shortSide: 360, bitrate: 800_000),
        Step(shortSide: 720, bitrate: 3_500_000),
        Step(shortSide: 1080, bitrate: 7_500_000),
    ])

    /// Steps that don't enlarge the film. A film smaller than every step keeps its own size.
    func fitting(shortSide: Int) -> [Step] {
        let fit = steps.filter { $0.shortSide <= shortSide }
        guard let last = steps.first else { return [] }
        return fit.isEmpty ? [Step(shortSide: shortSide, bitrate: last.bitrate)] : fit
    }
}

public enum EncodeError: LocalizedError {
    case noVideo
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .noVideo: "This file has no video."
        case .failed(let why): "The film could not be converted. \(why)"
        }
    }
}

public struct FilmInfo: Sendable {
    public var duration: Double
    public var width: Int
    public var height: Int
    public var frameRate: Double
    public var hasAudio: Bool
}

/// Reads the film once and writes every quality at the same time, on the Mac's video hardware.
public struct Encoder: Sendable {
    public var ladder: Ladder
    public var pieceLength: Double

    public init(ladder: Ladder = .standard, pieceLength: Double = 4) {
        self.ladder = ladder
        self.pieceLength = pieceLength
    }

    public static func inspect(_ url: URL) async throws -> FilmInfo {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw EncodeError.noVideo }
        let (size, turn, rate) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate)
        let shown = CGRect(origin: .zero, size: size).applying(turn)
        return FilmInfo(
            duration: try await asset.load(.duration).seconds,
            width: Int(shown.width.rounded()), height: Int(shown.height.rounded()),
            frameRate: Double(rate),
            hasAudio: try await !asset.loadTracks(withMediaType: .audio).isEmpty)
    }

    /// `seal` receives each piece with its index and returns the bytes to store.
    public func encode(
        _ url: URL, into folder: URL,
        seal: @escaping @Sendable (_ piece: Data, _ rendition: Int, _ index: Int) throws -> Data,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> [Rendition] {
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

        var audio: AVAssetReaderAudioMixOutput?
        if !audioTracks.isEmpty {
            let mix = AVAssetReaderAudioMixOutput(
                audioTracks: audioTracks,
                audioSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                    AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ])
            reader.add(mix)
            audio = mix
        }

        let shortSide = min(info.width, info.height)
        let outputs = try ladder.fitting(shortSide: shortSide).enumerated().map { index, step in
            let scale = Double(step.shortSide) / Double(shortSide)
            let even = { (v: Int) in max(2, Int((Double(v) * scale / 2).rounded()) * 2) }
            return try Output(
                index: index, file: folder.appending(path: "\(step.shortSide).bin"),
                width: even(info.width), height: even(info.height), bitrate: step.bitrate,
                frameRate: info.frameRate, pieceLength: pieceLength, audio: audio != nil, seal: seal)
        }

        guard reader.startReading() else { throw EncodeError.failed(reader.error?.localizedDescription ?? "") }
        for o in outputs { try o.start() }

        let length = info.duration
        let source = Source(reader: reader, video: video, audio: audio)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await source.pump(.video, to: outputs) { progress(min(1, $0 / max(length, 0.001))) }
            }
            if audio != nil {
                group.addTask { try await source.pump(.audio, to: outputs) { _ in } }
            }
            try await group.waitForAll()
        }
        if reader.status == .failed { throw EncodeError.failed(reader.error?.localizedDescription ?? "") }
        var done: [Rendition] = []
        for o in outputs { done.append(try await o.finish()) }
        return done
    }
}

/// Hands each decoded frame to every output, waiting until all of them have room.
private final class Source: @unchecked Sendable {
    enum Kind { case video, audio }
    let reader: AVAssetReader
    let video: AVAssetReaderOutput
    let audio: AVAssetReaderOutput?

    init(reader: AVAssetReader, video: AVAssetReaderOutput, audio: AVAssetReaderOutput?) {
        (self.reader, self.video, self.audio) = (reader, video, audio)
    }

    func pump(_ kind: Kind, to outputs: [Output], at: @escaping (Double) -> Void) async throws {
        let from = kind == .video ? video : audio!
        while let sample = from.copyNextSampleBuffer() {
            try Task.checkCancellation()
            for o in outputs {
                let input = kind == .video ? o.video : o.audio!
                while !input.isReadyForMoreMediaData {
                    if o.writer.status == .failed { throw EncodeError.failed(o.writer.error?.localizedDescription ?? "") }
                    try await Task.sleep(for: .milliseconds(3))
                }
                guard input.append(sample) else {
                    throw EncodeError.failed(o.writer.error?.localizedDescription ?? "")
                }
            }
            at(sample.presentationTimeStamp.seconds)
        }
        for o in outputs { (kind == .video ? o.video : o.audio!).markAsFinished() }
    }
}

private final class Output: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
    let writer: AVAssetWriter
    let video: AVAssetWriterInput
    let audio: AVAssetWriterInput?
    private let index: Int
    private let file: URL
    private let handle: FileHandle
    private let size: (Int, Int)
    private let seal: @Sendable (Data, Int, Int) throws -> Data
    private var pieces: [Rendition.Piece] = []
    private var offset = 0
    private var header = Data()
    private var failure: Error?

    init(index: Int, file: URL, width: Int, height: Int, bitrate: Int, frameRate: Double, pieceLength: Double, audio: Bool,
         seal: @escaping @Sendable (Data, Int, Int) throws -> Data) throws {
        (self.index, self.file, self.size, self.seal) = (index, file, (width, height), seal)
        FileManager.default.createFile(atPath: file.path, contents: nil)
        handle = try FileHandle(forWritingTo: file)
        writer = AVAssetWriter(contentType: .mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(seconds: pieceLength, preferredTimescale: 600)
        writer.initialSegmentStartTime = .zero

        // Fewer bits for small frame rates, more for 50 and 60 frames per second.
        let rate = Int(Double(bitrate) * (frameRate > 40 ? 1.5 : 1))
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoScalingModeKey: AVVideoScalingModeResize,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: rate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalDurationKey: pieceLength / 2,
                AVVideoExpectedSourceFrameRateKey: max(1, Int(frameRate.rounded())),
                AVVideoAllowFrameReorderingKey: true,
            ],
        ])
        video.expectsMediaDataInRealTime = false
        writer.add(video)
        if audio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 160_000,
            ])
            input.expectsMediaDataInRealTime = false
            writer.add(input)
            self.audio = input
        } else {
            self.audio = nil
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
        let reports = segmentReport?.trackReports ?? []
        let duration = (reports.first { $0.mediaType == .video } ?? reports.first)?.duration.seconds ?? 0
        do {
            let sealed = try seal(data, index, pieces.count)
            try handle.write(contentsOf: sealed)
            pieces.append(.init(offset: offset, length: sealed.count, duration: duration))
            offset += sealed.count
        } catch {
            failure = error
        }
    }

    func finish() async throws -> Rendition {
        await writer.finishWriting()
        try handle.close()
        if let failure { throw failure }
        guard writer.status == .completed, !pieces.isEmpty, !header.isEmpty else {
            throw EncodeError.failed(writer.error?.localizedDescription ?? "No video came out.")
        }
        let media = pieces.filter { $0.duration > 0 }
        let total = media.reduce(0) { $0 + $1.duration }
        return Rendition(
            file: file.lastPathComponent, width: size.0, height: size.1,
            codecs: Self.codecs(header, audio: audio != nil),
            peak: media.map { Int(Double($0.length * 8) / $0.duration) }.max() ?? 0,
            average: total > 0 ? Int(Double(offset * 8) / total) : 0,
            header: header, pieces: pieces)
    }

    /// The profile and level sit in the three bytes after the version byte of the `avcC` box.
    static func codecs(_ header: Data, audio: Bool) -> String {
        var name = "avc1.640028"
        if let r = header.range(of: Data("avcC".utf8)), r.upperBound + 4 <= header.endIndex {
            name = "avc1." + header[(r.upperBound + 1)..<(r.upperBound + 4)].map { String(format: "%02x", $0) }.joined()
        }
        return audio ? name + ",mp4a.40.2" : name
    }
}
