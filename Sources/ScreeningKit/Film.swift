@preconcurrency import AVFoundation
import Foundation

public enum Access: Encodable, Sendable, Equatable {
    /// The key is in the page: anyone who finds the page can watch.
    case open
    /// The key is only in the link, after the `#`. Browsers never send that part to the storage.
    case link
    /// The key is in the page, locked with a password.
    case password(String)

    public func encode(to encoder: any Swift.Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .open: try value.encode("open")
        case .link: try value.encode("link")
        case .password(let password): try value.encode(["password": password])
        }
    }
}

public struct Captions: Codable, Sendable, Equatable {
    public var label: String
    public var language: String
    /// Empty once the captions have a locked file of their own.
    public var vtt: String
    var file: Download?

    public init(label: String, language: String, vtt: String) { (self.label, self.language, self.vtt) = (label, language, vtt) }

    /// Reads .vtt or .srt. `film.fr.srt` gives French; without a language in the name it is English.
    public init(file: URL) throws {
        self = try Engine.ask("captions", ["name": file.lastPathComponent], Data(contentsOf: file))
    }
}

/// Everything the player needs to know. Encrypted before it leaves the Mac.
public struct Details: Codable, Sendable, Equatable {
    public var title: String
    public var by: String
    public var note: String
    public var duration: Double
    public var width: Int
    public var height: Int
    public var frameRate: Double
    /// Viewers can write notes about moments of the film.
    public var asksForNotes: Bool
    /// JPEG.
    public var poster: Data
    public var captions: [Captions]
    public var renditions: [Rendition]
    /// Only when the film has several, with the usual one first. A single sound travels with the picture.
    public var sounds: [Sound] = []
    public var chapters: [Chapter] = []
    public var downloads: [Download] = []
    /// Other qualities are still being made.
    public var growing = false
}

/// Sound with a file of its own.
public struct Sound: Codable, Sendable, Equatable {
    public var label: String
    public var language: String
    public var rendition: Rendition
}

public struct Chapter: Codable, Sendable, Equatable {
    /// Seconds.
    public var time: Double
    public var title: String
}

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
    /// Of the file, for its encryption. Without it, its place in the list counts.
    var number: Int?
    /// The film's own picture, as it is.
    var original: Bool?
    var hdr: Bool?
}

/// A file that viewers can save.
public struct Download: Codable, Sendable, Equatable, Identifiable {
    /// Also the file's name next to the video.
    public var id: String
    public var name: String
    public var size: Int
}

/// A converted film.
public struct Prepared: Encodable, Sendable {
    /// Name of the page and of the folder with the video.
    public var slug: String
    /// Where the video files are now.
    public var folder: URL
    /// The film's key: 32 random bytes.
    public var master: Data
    public var details: Details

    public func encode(to encoder: any Swift.Encoder) throws {
        enum Name: CodingKey { case slug, folder, master, details }
        var fields = encoder.container(keyedBy: Name.self)
        try fields.encode(slug, forKey: .slug)
        try fields.encode(folder.path, forKey: .folder)
        try fields.encode(master, forKey: .master)
        try fields.encode(details, forKey: .details)
    }
}

public struct Studio: Sendable {
    public var encoder: Encoder
    public init(encoder: Encoder = Encoder()) { self.encoder = encoder }

    public static func newKey() throws -> Data { try Engine.bytes("newMaster") }

    /// Converts and encrypts a film into `folder`. Nothing is uploaded yet. `named` puts the title in the address, which
    /// everybody who sees the link or the storage can read. `keeps` says whether the film's own picture stays as it is, if it can:
    /// then `grow` makes the other qualities later.
    public func prepare(_ original: Original, title: String, by: String = "", note: String = "", posterAt: Double? = nil,
                        asksForNotes: Bool = false, named: Bool = false, keeps: Bool = false, into folder: URL, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> Prepared {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let master = try Self.newKey(), (film, info) = (original.film, original.info)
        var made: Encoder.Made?
        if keeps, original.way != .convert { made = try await encoder.keep(original, into: folder, master: master, progress: progress) }
        let growing = try made != nil && !original.beside().isEmpty
        let done = if let made { made } else { try await encoder.encode(film, sounds: original.sounds, into: folder, master: master, progress: progress) }
        var cover = posterAt
        if cover == nil { cover = await Self.goodCover(film, duration: info.duration) }
        let details = Details(
            title: title, by: by, note: note, duration: info.duration, width: info.width, height: info.height, frameRate: info.frameRate,
            asksForNotes: asksForNotes, poster: try await Self.poster(film, at: cover ?? 0), captions: original.captions, renditions: done.renditions,
            sounds: done.sounds, chapters: original.chapters, growing: growing)
        var ready = Prepared(slug: try Engine.ask("slug", ["title": named ? title : ""]), folder: folder, master: master, details: details)
        ready.details = try Engine.ask("lockCaptions", ["film": ready])
        return ready
    }

    /// Makes the other qualities of a film that is shown with its own picture.
    public func grow(_ original: Original, _ claim: Claim, into folder: URL, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> [Rendition] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let (shown, first) = (claim.details.renditions[0], claim.details.renditions.count + claim.details.sounds.count)
        return try await encoder.grow(original.film, original.beside(), like: shown.pieces, first: first, into: folder, master: claim.master, progress: progress)
    }

    /// Puts a film in a storage. Files that arrived in an earlier try are not sent again.
    public static func upload(_ film: Prepared, access: Access, to storage: Storage, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        try await storage.run(Engine.ask("upload", ["film": film, "access": access, "address": storage.link(film.slug)]), skipping: storage.list("\(film.slug).files/"), progress: progress)
    }

    // MARK: Cover

    public static func poster(_ film: URL, at seconds: Double) async throws -> Data {
        let maker = AVAssetImageGenerator(asset: AVURLAsset(url: film))
        maker.appliesPreferredTrackTransform = true
        maker.maximumSize = CGSize(width: 1280, height: 1280)
        let image = try await maker.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
        let out = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return Data() }
        CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        CGImageDestinationFinalize(target)
        return out as Data
    }

    /// The time of a frame worth showing.
    public static func goodCover(_ film: URL, duration: Double) async -> Double {
        let maker = AVAssetImageGenerator(asset: AVURLAsset(url: film))
        maker.appliesPreferredTrackTransform = true
        maker.maximumSize = CGSize(width: 96, height: 96)
        maker.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        maker.requestedTimeToleranceAfter = maker.requestedTimeToleranceBefore
        var best = (score: -1.0, time: duration / 3)
        for time in (try? Engine.ask("coverTimes", ["duration": duration]) as [Double]) ?? [] {
            guard let shot = try? await maker.image(at: CMTime(seconds: time, preferredTimescale: 600)), let score = try? appeal(shot.image) else { continue }
            // The frame that was really looked at, which may be a little off the time asked for.
            if score > best.score { best = (score, shot.actualTime.seconds) }
        }
        return best.time
    }

    static func appeal(_ image: CGImage) throws -> Double {
        let (w, h) = (image.width, image.height)
        var pixels = Data(count: w * h * 4)
        pixels.withUnsafeMutableBytes { raw in
            let canvas = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            canvas?.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return try Engine.ask("appeal", [:], pixels)
    }
}
