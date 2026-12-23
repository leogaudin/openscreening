@preconcurrency import AVFoundation
import Foundation

public enum Access: Sendable, Equatable {
    /// The key is in the page: anyone who finds the page can watch.
    case open
    /// The key is only in the link, after the `#`. Browsers never send that part to the storage.
    case link
    /// The key is in the page, locked with a password.
    case password(String)
}

public struct Captions: Codable, Sendable, Equatable {
    public var label: String
    public var language: String
    public var vtt: String

    public init(label: String, language: String, vtt: String) {
        (self.label, self.language, self.vtt) = (label, language, vtt)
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
    public var downloads: [Download] = []
}

/// A file that viewers can save. It is locked in chunks, so that the browser can open it piece by piece.
public struct Download: Codable, Sendable, Equatable, Identifiable {
    /// Also the file's name next to the video.
    public var id: String
    public var name: String
    public var size: Int

    /// Must match player.js. A nonce and a tag come with every chunk.
    static let chunk = 4 << 20, sealed = chunk + 28
    static let prefix = "d-"

    var chunks: Int { Self.chunks(size) }
    static func chunks(_ size: Int) -> Int { (size + chunk - 1) / chunk }
    static func sealedSize(_ size: Int) -> Int { size + chunks(size) * (sealed - chunk) }
}

/// What the page says in the clear.
struct Envelope: Codable {
    var v = 1
    /// Folder of the video files, next to the page.
    var files: String
    var details: Data
    var key: Data?
    /// Only next to an open key: the relay writes them into the page for previews and search.
    var title: String?, note: String?
    var lock: Lock?
}

public struct Prepared: Sendable {
    /// Name of the page and of the folder with the video.
    public var slug: String
    public var folder: URL
    public var vault: Vault
    public var details: Details

    static let cover = "cover.jpg"
    var coverKey: String { "\(slug).files/\(Self.cover)" }
    public var bytes: Int { details.renditions.reduce(0) { $0 + ($1.pieces.last.map { $0.offset + $0.length } ?? 0) } }
}

public struct Studio: Sendable {
    public var encoder: Encoder
    public init(encoder: Encoder = Encoder()) { self.encoder = encoder }

    /// Converts and encrypts a film into `folder`. Nothing is uploaded yet. `named` puts the title in the address, which
    /// everybody who sees the link or the storage can read.
    public func prepare(_ film: URL, title: String, by: String = "", note: String = "", captions: [Captions] = [], posterAt: Double? = nil,
                        asksForNotes: Bool = false, named: Bool = false, into folder: URL, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> Prepared {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let vault = try Vault()
        let info = try await Encoder.inspect(film)
        let renditions = try await encoder.encode(
            film, into: folder,
            seal: { data, rendition, piece in try vault.sealPiece(data, rendition: rendition, piece: piece) },
            progress: progress)
        var cover = posterAt
        if cover == nil { cover = await Self.goodCover(film, duration: info.duration) }
        let poster = try await Self.poster(film, at: cover ?? 0)
        let details = Details(
            title: title, by: by, note: note, duration: info.duration, width: info.width, height: info.height,
            frameRate: info.frameRate, asksForNotes: asksForNotes, poster: poster, captions: captions, renditions: renditions)
        return Prepared(slug: Self.slug(named ? title : ""), folder: folder, vault: vault, details: details)
    }

    /// The page and the secret part of the link, if there is one. `address` is where the page will be, for link previews.
    public static func page(_ film: Prepared, access: Access, address: URL? = nil) throws -> (html: Data, fragment: String?) {
        let html = try page(film, door: Door(access, vault: film.vault), address: address)
        return (html, access == .link ? film.vault.master.base64URL : nil)
    }

    static func page(_ film: Prepared, door: Door, address: URL?) throws -> Data {
        let json = String(decoding: try sealed(film, door: door), as: UTF8.self)
        let template = try String(contentsOf: Bundle.module.url(forResource: "player", withExtension: "html")!, encoding: .utf8)
        let head = head(film, door: door, address: address)
        return Data(template.replacing(/%(HEAD|FILM)%/) { $0.1 == "HEAD" ? head : json }.utf8)
    }

    /// The film's part of the page, as JSON.
    static func sealed(_ film: Prepared, door: Door) throws -> Data {
        var envelope = Envelope(files: film.slug + ".files", details: try film.vault.sealDetails(JSONEncoder().encode(film.details)))
        switch door {
        case .open: (envelope.key, envelope.title, envelope.note) = (film.vault.master, film.details.title, film.details.note)
        case .link: break
        case .lock(let lock): envelope.lock = lock
        }
        let coder = JSONEncoder()
        coder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try coder.encode(envelope)
    }

    /// Only an open film shows its name and cover to search engines and chat apps.
    private static func head(_ film: Prepared, door: Door, address: URL?) -> String {
        guard case .open = door else { return "<title>Private screening</title>\n<meta name=\"robots\" content=\"noindex\">" }
        let title = escape(film.details.title)
        var lines = ["<title>\(title)</title>", "<meta property=\"og:title\" content=\"\(title)\">", "<meta property=\"og:type\" content=\"video.other\">"]
        if !film.details.note.isEmpty { lines.append("<meta property=\"og:description\" content=\"\(escape(film.details.note))\">") }
        if let address {
            let cover = address.deletingLastPathComponent().appending(path: film.coverKey)
            lines.append("<meta property=\"og:image\" content=\"\(escape(cover.absoluteString))\">\n<meta name=\"twitter:card\" content=\"summary_large_image\">")
        }
        return lines.joined(separator: "\n")
    }

    /// Puts the page online, or replaces it. The cover is a file of its own only while everyone may watch.
    static func publish(_ film: Prepared, door: Door, to storage: Storage) async throws {
        let html = try page(film, door: door, address: storage.link(film.slug))
        let isOpen = if case .open = door { true } else { false }
        if isOpen { try await storage.put(film.details.poster, key: film.coverKey, type: "image/jpeg", cache: "no-cache") }
        try await storage.put(try gzip(html), key: film.slug, type: "text/html; charset=utf-8", cache: "no-cache", gzip: true)
        if !isOpen { try await storage.delete(film.coverKey) }
    }

    /// Files that arrived in an earlier try are not sent again.
    public static func upload(_ film: Prepared, access: Access, to storage: Storage,
                              progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        let counter = Counter(total: film.bytes, report: progress)
        let there = try await storage.list("\(film.slug).files/")
        for r in film.details.renditions {
            let size = r.pieces.reduce(0) { $0 + $1.length }
            if there["\(film.slug).files/\(r.file)"] == size {
                counter.add(size)
                continue
            }
            try await storage.put(file: film.folder.appending(path: r.file), key: "\(film.slug).files/\(r.file)", type: "application/octet-stream") {
                counter.add($0)
            }
        }
        // The page goes last: a link never leads to a film that is still on its way.
        try await publish(film, door: Door(access, vault: film.vault), to: storage)
        let link = storage.link(film.slug)
        return access == .link ? URL(string: link.absoluteString + "#" + film.vault.master.base64URL)! : link
    }

    /// A readable name with enough randomness that nobody finds the film by guessing.
    static func slug(_ title: String) -> String {
        let words = title.applyingTransform(.toLatin, reverse: false)?.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil) ?? ""
        let name = words.split { !$0.isASCII || !($0.isLetter || $0.isNumber) }.prefix(6).joined(separator: "-")
        return name.isEmpty ? tail() : "\(name)-\(tail())"
    }

    static func tail() -> String {
        let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
        return String((0..<12).map { _ in alphabet.randomElement()! })
    }

    static func escape(_ s: String) -> String {
        s.replacing("&", with: "&amp;").replacing("<", with: "&lt;").replacing(">", with: "&gt;").replacing("\"", with: "&quot;")
    }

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

    /// The time of a frame worth showing: bright enough, with contrast and colour. Title cards and fades score low.
    public static func goodCover(_ film: URL, duration: Double) async -> Double {
        let maker = AVAssetImageGenerator(asset: AVURLAsset(url: film))
        maker.appliesPreferredTrackTransform = true
        maker.maximumSize = CGSize(width: 96, height: 96)
        maker.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        maker.requestedTimeToleranceAfter = maker.requestedTimeToleranceBefore
        var best = (score: -1.0, time: duration / 3)
        for i in 1...16 {
            let time = duration * Double(i) / 18
            guard let shot = try? await maker.image(at: CMTime(seconds: time, preferredTimescale: 600)) else { continue }
            let score = Self.appeal(shot.image)
            // The frame that was really looked at, which may be a little off the time asked for.
            if score > best.score { best = (score, shot.actualTime.seconds) }
        }
        return best.time
    }

    static func appeal(_ image: CGImage) -> Double {
        let (w, h) = (image.width, image.height)
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = px.withUnsafeMutableBytes { raw in
            guard let c = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return 0 }
        var (sum, squares, colour, lit) = (0.0, 0.0, 0.0, 0.0)
        for i in stride(from: 0, to: px.count, by: 4) {
            let (r, g, b) = (Double(px[i]) / 255, Double(px[i + 1]) / 255, Double(px[i + 2]) / 255)
            let y = 0.21 * r + 0.72 * g + 0.07 * b
            sum += y
            squares += y * y
            colour += max(r, g, b) - min(r, g, b)
            if y > 0.08 { lit += 1 }
        }
        let n = Double(w * h), mean = sum / n
        let contrast = max(0, squares / n - mean * mean).squareRoot()
        // White text on black has contrast too, but leaves most of the picture unlit.
        return (contrast + 0.7 * colour / n) * (lit / n) * (mean < 0.85 ? 1 : 0.3)
    }

    /// The gzip format is a deflate stream with a ten-byte header, a checksum and the length.
    static func gzip(_ data: Data) throws -> Data {
        var out = Data([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0x13])
        out.append(try (data as NSData).compressed(using: .zlib) as Data)
        for value in [crc32(data), UInt32(truncatingIfNeeded: data.count)] {
            withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
        }
        return out
    }

    static func crc32(_ data: Data) -> UInt32 {
        ~data.reduce(~UInt32(0)) { crc, byte in
            (0..<8).reduce(crc ^ UInt32(byte)) { c, _ in c & 1 == 1 ? (c >> 1) ^ 0xEDB8_8320 : c >> 1 }
        }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var sent = 0
    let total: Int
    let report: @Sendable (Double) -> Void
    init(total: Int, report: @escaping @Sendable (Double) -> Void) { (self.total, self.report) = (total, report) }
    func add(_ n: Int) {
        let now = lock.withLock { sent += n; return sent }
        report(Double(now) / Double(max(total, 1)))
    }
}
