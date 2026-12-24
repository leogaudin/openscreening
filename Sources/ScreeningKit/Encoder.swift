@preconcurrency import AVFoundation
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
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .notAFilm: "This file could not be opened as a film."
        case .noVideo: "This file has no video."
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

    /// Films with several languages have a track for each, and only one of them is on. Cameras have a track for each microphone, all on.
    static func heard(in asset: AVAsset) async throws -> [AVAssetTrack] {
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        var on: [AVAssetTrack] = []
        for track in tracks where try await track.load(.isEnabled) { on.append(track) }
        return on.isEmpty ? Array(tracks.prefix(1)) : on
    }

    /// Every piece is locked with the film's key before it reaches the disk.
    func encode(_ url: URL, into folder: URL, master: Data, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> [Rendition] {
        let info = try await Self.inspect(url)
        let asset = AVURLAsset(url: url)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await Self.heard(in: asset)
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

        let outputs = try ladder.outputs(for: info).enumerated().map { index, output in
            try Output(output, index: index, into: folder, frameRate: info.frameRate, pieceLength: pieceLength, audio: audio != nil, master: master)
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
    private let output: Ladder.Output
    private let master: Data
    private let pieceLength: Double
    private var pieces: [Rendition.Piece] = []
    private var piece = Data()
    private var duration = 0.0
    private var offset = 0
    private var header = Data()
    private var failure: Error?

    init(_ output: Ladder.Output, index: Int, into folder: URL, frameRate: Double, pieceLength: Double, audio: Bool, master: Data) throws {
        (self.output, self.index, self.pieceLength, self.master, file) = (output, index, pieceLength, master, folder.appending(path: "\(output.size).bin"))
        FileManager.default.createFile(atPath: file.path, contents: nil)
        handle = try FileHandle(forWritingTo: file)
        writer = AVAssetWriter(contentType: .mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(seconds: pieceLength / 2, preferredTimescale: 600)
        writer.initialSegmentStartTime = .zero

        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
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
        piece += data
        self.duration += duration
        // The first two pieces are half as long: a player shows nothing before it has a whole one. Must match Cutter in mp4.rs.
        if pieces.count < 2 || self.duration + 0.01 >= pieceLength { seal() }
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
        return try Engine.ask("rendition", ["file": file.lastPathComponent, "width": output.width, "height": output.height, "audio": audio != nil, "pieces": pieces], header)
    }
}
