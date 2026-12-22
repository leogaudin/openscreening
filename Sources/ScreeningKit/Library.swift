import Foundation
import Security

/// One film in the library. Its secrets are in the keychain, never in this file.
public struct Film: Codable, Sendable, Identifiable, Equatable {
    public enum Kind: String, Codable, Sendable, CaseIterable { case link, password, open }

    public var id: UUID
    public var slug: String
    public var title: String
    public var kind: Kind
    public var duration: Double
    public var bytes: Int
    public var page: URL
    public var added: Date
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

    public func add(_ ready: Prepared, access: Access, page: URL) throws -> Film {
        let film = Film(id: UUID(), slug: ready.slug, title: ready.details.title, kind: access.kind, duration: ready.details.duration,
                        bytes: ready.bytes, page: page, added: Date())
        try secrets.save(ready.vault.master, for: film.id.uuidString)
        try JSONEncoder().encode(ready.details).write(to: details(film), options: .atomic)
        try change { $0.append(film) }
        return film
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
    public func change(_ film: Film, access: Access, on storage: Storage) async throws -> Film {
        guard let master = secrets.load(film.id.uuidString) else { throw VaultError.badKey }
        let ready = Prepared(slug: film.slug, folder: folder, vault: try Vault(master: master), details: try read(film))
        _ = try await Studio.publish(ready, access: access, to: storage)
        var new = film
        new.kind = access.kind
        try change { list in list = list.map { $0.id == film.id ? new : $0 } }
        return new
    }

    /// Takes the film offline, page first, then forgets it.
    public func remove(_ film: Film, from storage: Storage) async throws {
        try await storage.delete(film.slug)
        for key in try await storage.list(film.slug + ".files/").keys { try await storage.delete(key) }
        try change { $0.removeAll { $0.id == film.id } }
        for file in [details(film), notesFile(film)] { try? FileManager.default.removeItem(at: file) }
        secrets.remove(film.id.uuidString)
    }

    private func notesFile(_ film: Film) -> URL { folder.appending(path: film.id.uuidString + ".notes.json") }
    private func details(_ film: Film) -> URL { folder.appending(path: film.id.uuidString + ".json") }
    private func read(_ film: Film) throws -> Details { try JSONDecoder().decode(Details.self, from: Data(contentsOf: details(film))) }

    private func change(_ edit: (inout [Film]) -> Void) throws {
        try lock.withLock {
            var new = list
            edit(&new)
            try JSONEncoder().encode(new).write(to: folder.appending(path: "library.json"), options: .atomic)
            list = new
        }
    }
}

extension Access {
    public var kind: Film.Kind {
        switch self {
        case .open: .open
        case .link: .link
        case .password: .password
        }
    }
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
