import Foundation
import Security

/// One film in the library. Its secrets are in the keychain, never in this file.
public struct Film: Codable, Sendable, Identifiable, Equatable {
    public enum Kind: String, Codable, Sendable, CaseIterable { case link, password, open }
    /// Where viewers get it from: this Mac, through the relay, or a storage.
    public enum Place: String, Codable, Sendable { case mac, storage }

    public var id: UUID
    public var slug: String
    public var title: String
    public var kind: Kind
    public var duration: Double
    public var bytes: Int
    public var page: URL
    public var added: Date
    public var place = Place.storage
    /// The key behind the password. The password itself is kept nowhere.
    var lock: Lock?
}

public protocol Secrets: Sendable {
    func save(_ data: Data, for name: String) throws
    func load(_ name: String) -> Data?
    func remove(_ name: String)
}

public struct Keychain: Secrets {
    let service: String
    public init(service: String) { self.service = service }

    struct Failure: LocalizedError {
        var status: OSStatus
        var errorDescription: String? { SecCopyErrorMessageString(status, nil) as String? ?? "Keychain error \(status)" }
    }

    private func query(_ name: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: name]
    }

    public func save(_ data: Data, for name: String) throws {
        let status = SecItemUpdate(query(name) as CFDictionary, [kSecValueData: data] as CFDictionary)
        guard status == errSecItemNotFound else {
            if status != errSecSuccess { throw Failure(status: status) }
            return
        }
        let added = SecItemAdd(query(name).merging([kSecValueData: data]) { $1 } as CFDictionary, nil)
        if added != errSecSuccess { throw Failure(status: added) }
    }

    public func load(_ name: String) -> Data? {
        var found: CFTypeRef?
        SecItemCopyMatching(query(name).merging([kSecReturnData: true]) { $1 } as CFDictionary, &found)
        return found as? Data
    }

    public func remove(_ name: String) { SecItemDelete(query(name) as CFDictionary) }
}

/// Forgets everything when the program ends.
public final class ShortMemory: Secrets, @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [String: Data] = [:]
    public init() {}
    public func save(_ data: Data, for name: String) { lock.withLock { kept[name] = data } }
    public func load(_ name: String) -> Data? { lock.withLock { kept[name] } }
    public func remove(_ name: String) { lock.withLock { kept[name] = nil } }
}

/// A file as viewers get it, and how to read a part of it.
public struct Shelved: Sendable {
    public var size: Int
    public var read: @Sendable (Range<Int>) throws -> Data
}

public enum LibraryError: LocalizedError {
    case noStorage, badRange

    public var errorDescription: String? {
        switch self {
        case .noStorage: "Connect the storage of this film first."
        case .badRange: "This part of the file can't be read."
        }
    }
}

/// The films that have been put online from this Mac, and what is needed to change them later.
public final class Library: @unchecked Sendable {
    private let folder: URL
    private let secrets: any Secrets
    private let lock = NSLock()
    private var list: [Film]

    public init(folder: URL, secrets: any Secrets) throws {
        (self.folder, self.secrets) = (folder, secrets)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let index = folder.appending(path: "library.json")
        // A damaged index must not be replaced by an empty one: it is the only record of what is online.
        list = FileManager.default.fileExists(atPath: index.path) ? try JSONDecoder().decode([Film].self, from: Data(contentsOf: index)) : []
    }

    public var films: [Film] { lock.withLock { list }.sorted { $0.added > $1.added } }

    /// Remembers a film that is in a storage.
    public func add(_ ready: Prepared, access: Access, page: URL) throws -> Film {
        try add(ready, door: Door(access, vault: ready.vault), page: page, place: .storage)
    }

    /// Shows a film from this Mac: its locked files move into the library.
    public func host(_ ready: Prepared, access: Access, page: URL) throws -> Film {
        let door = try Door(access, vault: ready.vault), shelf = shelf(ready.slug)
        try FileManager.default.createDirectory(at: shelf, withIntermediateDirectories: true)
        try write(ready, door: door)
        for r in ready.details.renditions { try FileManager.default.moveItem(at: ready.folder.appending(path: r.file), to: shelf.appending(path: r.file)) }
        return try add(ready, door: door, page: page, place: .mac)
    }

    /// Films on this Mac get new links when they go through another relay.
    public func move(to page: (_ slug: String) -> URL) throws {
        try change { list in for i in list.indices where list[i].place == .mac { list[i].page = page(list[i].slug) } }
    }

    private func add(_ ready: Prepared, door: Door, page: URL, place: Film.Place) throws -> Film {
        var film = Film(id: UUID(), slug: ready.slug, title: ready.details.title, kind: .link, duration: ready.details.duration,
                        bytes: ready.bytes, page: page, added: Date(), place: place)
        film.door = door
        try secrets.save(ready.vault.master, for: film.id.uuidString)
        try JSONEncoder().encode(ready.details).write(to: details(film), options: .atomic)
        try change { $0.append(film) }
        return film
    }

    // MARK: Films shown from this Mac

    private static let page = "film.json"
    private func shelf(_ slug: String) -> URL { folder.appending(path: slug + ".files") }

    private func write(_ film: Prepared, door: Door) throws {
        let folder = shelf(film.slug), cover = folder.appending(path: Prepared.cover)
        if case .open = door { try film.details.poster.write(to: cover, options: .atomic) }
        try Studio.sealed(film, door: door).write(to: folder.appending(path: Self.page), options: .atomic)
        // The cover is a file of its own only while anyone may watch.
        if case .open = door { return }
        try? FileManager.default.removeItem(at: cover)
    }

    /// Finds what a viewer asks for. Only films that are shown from this Mac are here.
    public func find(_ file: String, of slug: String) -> Shelved? {
        guard let film = films.first(where: { $0.slug == slug && $0.place == .mac }), file.wholeMatch(of: /[a-z0-9][a-z0-9-]*(\.[a-z]+)?/) != nil else { return nil }
        let url = shelf(slug).appending(path: file)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return nil }
        let read: @Sendable (Range<Int>) throws -> Data = { range in
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(range.lowerBound))
            guard let data = try handle.read(upToCount: range.count), data.count == range.count else { throw LibraryError.badRange }
            return data
        }
        guard file.hasPrefix(Download.prefix) else { return Shelved(size: size, read: read) }
        // Downloads lie here as they are, and are locked on their way out, one whole chunk at a time.
        guard let master = secrets.load(film.id.uuidString), let vault = try? Vault(master: master) else { return nil }
        let sealedSize = Download.sealedSize(size)
        return Shelved(size: sealedSize) { range in
            let (index, rest) = range.lowerBound.quotientAndRemainder(dividingBy: Download.sealed)
            guard rest == 0, range.upperBound == min(range.lowerBound + Download.sealed, sealedSize) else { throw LibraryError.badRange }
            let start = index * Download.chunk
            return try vault.sealChunk(read(start..<min(start + Download.chunk, size)), of: file, at: index)
        }
    }

    // MARK: Downloads

    public func downloads(_ film: Film) -> [Download] { (try? read(film).downloads) ?? [] }

    /// Offers a file next to the film. On this Mac it is a copy that shares its space with the original where the disk can do that.
    public func offer(_ file: URL, with film: Film, on storage: Storage?, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> Film {
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let download = Download(id: Download.prefix + Studio.tail(), name: file.lastPathComponent, size: size)
        if film.place == .mac {
            try FileManager.default.copyItem(at: file, to: shelf(film.slug).appending(path: download.id))
        } else {
            guard let storage else { throw LibraryError.noStorage }
            let ready = try prepared(film), locked = URL.temporaryDirectory.appending(path: "screening-" + download.id)
            defer { try? FileManager.default.removeItem(at: locked) }
            try Self.lock(file, download, with: ready.vault, into: locked)
            let total = Double(max(Download.sealedSize(size), 1)), sent = Sent()
            try await storage.put(file: locked, key: "\(film.slug).files/\(download.id)", type: "application/octet-stream") { progress(Double(sent.add($0)) / total) }
        }
        return try await edit(film, on: storage) { $0.downloads.append(download) }
    }

    public func withdraw(_ download: Download, from film: Film, on storage: Storage?) async throws -> Film {
        let new = try await edit(film, on: storage) { $0.downloads.removeAll { $0.id == download.id } }
        if film.place == .mac { try FileManager.default.removeItem(at: shelf(film.slug).appending(path: download.id)) }
        else { try await storage?.delete("\(film.slug).files/\(download.id)") }
        return new
    }

    private static func lock(_ file: URL, _ download: Download, with vault: Vault, into locked: URL) throws {
        FileManager.default.createFile(atPath: locked.path, contents: nil)
        let source = try FileHandle(forReadingFrom: file), target = try FileHandle(forWritingTo: locked)
        defer { try? source.close(); try? target.close() }
        for index in 0..<download.chunks {
            try autoreleasepool {
                let data = try source.read(upToCount: Download.chunk) ?? Data()
                try target.write(contentsOf: vault.sealChunk(data, of: download.id, at: index))
            }
        }
    }

    /// Changes what the page says about a film. Who can watch stays as it is.
    private func edit(_ film: Film, on storage: Storage?, _ edit: (inout Details) -> Void) async throws -> Film {
        var ready = try prepared(film)
        edit(&ready.details)
        try await publish(ready, door: film.door, place: film.place, on: storage)
        try JSONEncoder().encode(ready.details).write(to: details(film), options: .atomic)
        var new = film
        new.bytes = ready.bytes + ready.details.downloads.reduce(0) { $0 + $1.size }
        try replace(new)
        return new
    }

    private func publish(_ film: Prepared, door: Door, place: Film.Place, on storage: Storage?) async throws {
        if place == .mac { return try write(film, door: door) }
        guard let storage else { throw LibraryError.noStorage }
        try await Studio.publish(film, door: door, to: storage)
    }

    private func prepared(_ film: Film) throws -> Prepared {
        guard let master = secrets.load(film.id.uuidString) else { throw VaultError.badKey }
        return Prepared(slug: film.slug, folder: folder, vault: try Vault(master: master), details: try read(film))
    }

    /// The full link, with the secret part when the film needs one.
    public func link(_ film: Film) -> URL {
        guard film.kind == .link, let master = secrets.load(film.id.uuidString) else { return film.page }
        return URL(string: film.page.absoluteString + "#" + master.base64URL)!
    }

    public func poster(_ film: Film) -> Data? { try? read(film).poster }

    public func frameRate(_ film: Film) -> Double { (try? read(film).frameRate) ?? 25 }

    /// The notes that came back about a film.
    public func notes(_ film: Film) -> [Note] {
        (try? Data(contentsOf: notesFile(film))).flatMap { try? JSONDecoder().decode([Note].self, from: $0) } ?? []
    }

    public func save(_ notes: [Note], for film: Film) throws {
        try JSONEncoder().encode(notes).write(to: notesFile(film), options: .atomic)
    }

    /// Writes a new page for a film that is already online. The video files stay as they are.
    public func change(_ film: Film, access: Access, on storage: Storage?) async throws -> Film {
        let ready = try prepared(film)
        var new = film
        new.door = try Door(access, vault: ready.vault)
        try await publish(ready, door: new.door, place: film.place, on: storage)
        try replace(new)
        return new
    }

    /// Takes the film offline, page first, then forgets it.
    public func remove(_ film: Film, from storage: Storage?) async throws {
        if film.place == .storage {
            guard let storage else { throw LibraryError.noStorage }
            try await storage.delete(film.slug)
            for key in try await storage.list(film.slug + ".files/").keys { try await storage.delete(key) }
        }
        try change { $0.removeAll { $0.id == film.id } }
        for file in [details(film), notesFile(film), shelf(film.slug)] { try? FileManager.default.removeItem(at: file) }
        secrets.remove(film.id.uuidString)
    }

    private func notesFile(_ film: Film) -> URL { folder.appending(path: film.id.uuidString + ".notes.json") }
    private func details(_ film: Film) -> URL { folder.appending(path: film.id.uuidString + ".json") }
    private func read(_ film: Film) throws -> Details { try JSONDecoder().decode(Details.self, from: Data(contentsOf: details(film))) }

    private func replace(_ film: Film) throws { try change { list in list = list.map { $0.id == film.id ? film : $0 } } }

    private func change(_ edit: (inout [Film]) -> Void) throws {
        try lock.withLock {
            var new = list
            edit(&new)
            try JSONEncoder().encode(new).write(to: folder.appending(path: "library.json"), options: .atomic)
            list = new
        }
    }
}

extension Film {
    var door: Door {
        get { kind == .open ? .open : lock.map(Door.lock) ?? .link }
        set {
            switch newValue {
            case .open: (kind, lock) = (.open, nil)
            case .link: (kind, lock) = (.link, nil)
            case .lock(let new): (kind, lock) = (.password, new)
            }
        }
    }
}

private final class Sent: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = 0
    func add(_ n: Int) -> Int { lock.withLock { bytes += n; return bytes } }
}

extension Storage {
    public enum Trouble: LocalizedError, Equatable {
        case notPublic(Int), noRanges, notSecure

        public var errorDescription: String? {
            switch self {
            case .notPublic(let status): "The upload worked, but viewers can't reach it at the public address (\(status))."
            case .noRanges: "The public address can't send parts of a file, which video needs."
            case .notSecure: "The public address must start with https."
            }
        }
    }

    /// Uploads a small file, reads part of it back the way a viewer would, and deletes it.
    public func check() async throws {
        let host = publicBase.host() ?? ""
        let isThisMac = host == "localhost" || host.hasSuffix(".localhost") || host == "127.0.0.1"
        guard publicBase.scheme == "https" || isThisMac else { throw Trouble.notSecure }
        let key = "openscreening-check-\(UUID().uuidString.prefix(8))"
        try await put(Data("0123456789".utf8), key: key, type: "text/plain", cache: "no-store")
        let seen: Result<Void, Error>
        do {
            var request = URLRequest(url: link(key), cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
            request.setValue("bytes=2-4", forHTTPHeaderField: "range")
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status == 206, data == Data("234".utf8) { seen = .success(()) }
            else { seen = .failure((200..<300).contains(status) ? Trouble.noRanges : Trouble.notPublic(status)) }
        } catch {
            seen = .failure(error)
        }
        try await delete(key)
        try seen.get()
    }
}
