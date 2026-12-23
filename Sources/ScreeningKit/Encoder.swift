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

/// The qualities to make. A size is the height of the 16:9 frame that the film fills: 1920 × 800 is a 1080 film.
public struct Ladder: Sendable, Equatable {
    public struct Step: Sendable, Equatable {
        public var size: Int
        /// For a full 16:9 picture.
        public var bitrate: Int
    }

    public var steps: [Step]

    public static let standard = Ladder(steps: [
        Step(size: 360, bitrate: 800_000),
        Step(size: 720, bitrate: 3_500_000),
        Step(size: 1080, bitrate: 7_500_000),
    ])
    public static let ultra = Ladder(steps: standard.steps + [Step(size: 2160, bitrate: 22_000_000)])

    public static func size(width: Int, height: Int) -> Int {
        max(min(width, height), Int((Double(max(width, height)) * 9 / 16).rounded()))
    }

    /// The film is never enlarged, and its own size is the best quality unless the ladder ends below it.
    func fitting(_ film: Int) -> [Step] {
        guard let top = steps.last, film < top.size else { return steps }
        // A step just below the film's own size would only cost storage.
        let below = steps.filter { Double($0.size) <= Double(film) * 0.85 }
        let next = steps.first { $0.size >= film } ?? top
        let bitrate = Double(next.bitrate) * pow(Double(film) / Double(next.size), 1.5)
        return below + [Step(size: film, bitrate: Int(bitrate))]
    }

    /// How much of its 16:9 frame the film covers.
    static func share(width: Int, height: Int) -> Double {
        let size = Double(size(width: width, height: height))
        return Double(width * height) / (size * size * 16 / 9)
    }

    /// About how much storage a film takes.
    public func bytes(for film: FilmInfo) -> Int {
        let bitrate = fitting(Self.size(width: film.width, height: film.height)).reduce(0) { $0 + $1.bitrate }
        return Int(Double(bitrate) * Self.share(width: film.width, height: film.height) * film.duration / 8)
    }
}

public enum EncodeError: LocalizedError, Equatable {
    case notAFilm
    case noVideo
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .notAFilm: "This file could not be opened as a film."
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
        guard let tracks = try? await asset.loadTracks(withMediaType: .video) else { throw EncodeError.notAFilm }
        guard let track = tracks.first else { throw EncodeError.noVideo }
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

        let film = Ladder.size(width: info.width, height: info.height)
        let share = Ladder.share(width: info.width, height: info.height)
        let outputs = try ladder.fitting(film).enumerated().map { index, step in
            let scale = Double(step.size) / Double(film)
            let even = { (v: Int) in max(2, Int((Double(v) * scale / 2).rounded()) * 2) }
            return try Output(
                index: index, file: folder.appending(path: "\(step.size).bin"),
                width: even(info.width), height: even(info.height), bitrate: Int(Double(step.bitrate) * share),
                frameRate: info.frameRate, pieceLength: pieceLength, audio: audio != nil, seal: seal)
        }

        guard reader.startReading() else { throw EncodeError.failed(reader.error?.localizedDescription ?? "") }
        for o in outputs { try o.start() }

        let source = Source(reader: reader, video: video, audio: audio, length: try await asset.load(.duration), frame: composition.frameDuration)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await source.pump(.video, to: outputs) { progress(min(1, $0 / max(info.duration, 0.001))) }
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

/// Hands each decoded frame to every output, waiting until all of them have room. Picture and sound both go on until the film
/// is over, with the last picture or with silence: a browser stops where one of them ends, and never finishes the film.
private final class Source: @unchecked Sendable {
    enum Kind { case video, audio }
    let reader: AVAssetReader
    let video: AVAssetReaderOutput
    let audio: AVAssetReaderOutput?
    let length: CMTime
    let frame: CMTime

    init(reader: AVAssetReader, video: AVAssetReaderOutput, audio: AVAssetReaderOutput?, length: CMTime, frame: CMTime) {
        (self.reader, self.video, self.audio, self.length, self.frame) = (reader, video, audio, length, frame)
    }

    func pump(_ kind: Kind, to outputs: [Output], at: @escaping (Double) -> Void) async throws {
        let from = kind == .video ? video : audio!
        var last: CMSampleBuffer?
        while let sample = try from.copyNextSampleBuffer() ?? filler(kind, after: last) {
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
            last = sample
        }
        for o in outputs { (kind == .video ? o.video : o.audio!).markAsFinished() }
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
        // Encoded sound can be a few milliseconds longer than the film. A piece with nothing else would stop the player.
        guard let duration = segmentReport?.trackReports.first(where: { $0.mediaType == .video })?.duration.seconds, duration > 0 else { return }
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
        let total = pieces.reduce(0) { $0 + $1.duration }
        return Rendition(
            file: file.lastPathComponent, width: size.0, height: size.1,
            codecs: Self.codecs(header, audio: audio != nil),
            peak: pieces.map { Int(Double($0.length * 8) / $0.duration) }.max() ?? 0,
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
