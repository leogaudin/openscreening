@preconcurrency import AVFoundation
import VideoToolbox

/// A film as people have it on their Mac, and what comes along in it.
public struct Original: Sendable {
    /// What Apple's frameworks read. For an MKV or WebM this is a small file that says where everything is in there.
    public let film: URL
    /// What people chose.
    public let file: URL
    public let info: FilmInfo
    /// What viewers can choose from: the languages of the film, and commentaries.
    public var sounds: [Mix]
    public var captions: [Captions]
    public var chapters: [Chapter]
    /// The kinds of sound that macOS doesn't know, such as DTS. They stay out.
    public let missing: [String]
    /// What browsers can do with its picture as it is.
    public let way: Way
    private let picture: Encoder.Picture
    private let helper: URL?

    public enum Way: String, Decodable, Sendable {
        case keep
        /// Browsers could play it, but it needs a fast connection.
        case heavy
        case convert
    }

    /// Of a film that Apple's frameworks can't open, the engine makes one they can, in `folder`. That takes hardly any room.
    public init(_ file: URL, helper folder: URL = .temporaryDirectory.appending(path: "original-\(UUID().uuidString)")) async throws {
        self.file = file
        guard let opened = try Self.matroska(file, folder) else {
            (film, info, missing, helper) = (file, try await Encoder.inspect(file), [], nil)
            sounds = try await Encoder.sounds(of: file)
            (captions, chapters) = (await Encoder.captions(of: file), await Encoder.chapters(of: file))
            (picture, way) = try await Encoder.picture(of: file, info)
            return
        }
        (film, helper) = (folder.appending(path: "film.mov"), folder)
        (sounds, captions, chapters, missing) = (opened.sounds, opened.captions, opened.chapters, opened.missing)
        do {
            info = try await Encoder.inspect(film)
            (picture, way) = try await Encoder.picture(of: film, info)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    var isHDR: Bool { picture.isHDR }
    /// Only some devices play it, until the other qualities are made.
    public var isForNewDevices: Bool { picture.codec == .hevc }
    /// Bits per second.
    public var bitrate: Int { picture.bitrate }

    /// What to make besides the film's own picture.
    func beside() throws -> [Ladder.Output] { try Engine.ask("beside", ["film": info, "codec": picture.codec.rawValue, "bitrate": picture.bitrate]) }

    /// About how much storage the film takes with its own picture.
    public var ownBytes: Int {
        let bits = Double(picture.bitrate + ((try? beside()) ?? []).reduce(0) { $0 + $1.bitrate } + sounds.count * 160_000)
        return Int(bits * info.duration / 8)
    }

    public func close() {
        if let helper { try? FileManager.default.removeItem(at: helper) }
    }

    private struct Opened: Decodable { var sounds: [Mix], captions: [Captions], chapters: [Chapter], missing: [String] }

    /// Nothing for every other kind of file.
    private static func matroska(_ file: URL, _ folder: URL) throws -> Opened? {
        let start = try FileHandle(forReadingFrom: file).read(upToCount: 4)
        guard start == Data([0x1A, 0x45, 0xDF, 0xA3]) else { return nil }
        // Macs can show VP9, but only for apps that ask.
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do { return try Engine.ask("matroska", ["file": file.path, "into": folder.appending(path: "film.mov").path]) } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }
}
