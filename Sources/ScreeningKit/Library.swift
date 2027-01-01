import Foundation
import Security

/// One film in the library. Its secrets are in the keychain, never in this file.
public struct Film: Codable, Sendable, Identifiable, Equatable {
    public enum Kind: String, Codable, Sendable, CaseIterable { case link, password, open }
    /// Where viewers get it from: this Mac, through the relay, or a storage.
    public enum Place: String, Codable, Sendable { case mac, storage }
    /// The key behind the password. The password itself is kept nowhere.
    struct Lock: Codable, Equatable { var salt: Data, rounds: Int, sealed: Data }

    public var id: UUID
    public var slug: String
    public var title: String
    public var kind: Kind
    public var duration: Double
    public var bytes: Int
    public var page: URL
    public var added: Date
    public var place: Place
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

/// What is needed to make the other qualities of a film.
public struct Claim: Decodable, Sendable {
    public var original: Data
    var master: Data
    public var details: Details
}

public enum LibraryError: LocalizedError {
    case noStorage
    public var errorDescription: String? { "Connect the storage of this film first." }
}

/// The films that have been put online from this Mac, and what is needed to change them later.
public final class Library: Sendable {
    private let number: UInt32

    public init(folder: URL, secrets: any Secrets) throws { number = try Engine.open(folder, secrets) }
    deinit { Engine.close(number) }

    private func ask<Answer: Decodable>(_ what: String, _ details: [String: any Encodable] = [:]) throws -> Answer {
        try Engine.ask(what, details.merging(["library": number]) { $1 })
    }

    public var films: [Film] { (try? ask("films")) ?? [] }

    /// Remembers a film that is in a storage.
    public func add(_ ready: Prepared, access: Access, page: URL) throws -> Film { try ask("add", ["film": ready, "access": access, "page": page]) }

    /// Shows a film from this Mac: its locked files move into the library.
    public func host(_ ready: Prepared, access: Access, page: URL) throws -> Film { try ask("host", ["film": ready, "access": access, "page": page]) }

    /// Films on this Mac get new links when they go through another relay: `base` is what comes before a film's name.
    public func move(to base: URL) throws { let _: Nothing = try ask("moveTo", ["base": base]) }

    /// The full link, with the secret part when the film needs one.
    public func link(_ film: Film) -> URL { (try? ask("link", ["film": film])) ?? film.page }

    /// Finds what a viewer asks for. Only films that are shown from this Mac are here.
    public func find(_ file: String, of slug: String) -> Shelved? {
        guard let size: Int = try? ask("find", ["slug": slug, "file": file]) else { return nil }
        return Shelved(size: size) { [self] range in
            try Engine.bytes("read", ["library": number, "slug": slug, "file": file, "start": range.lowerBound, "end": range.upperBound])
        }
    }

    // MARK: About a film

    private func details(_ film: Film) -> Details? { try? ask("details", ["film": film]) }
    public func downloads(_ film: Film) -> [Download] { details(film)?.downloads ?? [] }
    public func poster(_ film: Film) -> Data? { details(film)?.poster }
    public func frameRate(_ film: Film) -> Double { details(film)?.frameRate ?? 25 }

    /// The notes that came back about a film.
    public func notes(_ film: Film) -> [Note] { (try? ask("notes", ["film": film])) ?? [] }
    public func save(_ notes: [Note], for film: Film) throws { let _: Nothing = try ask("saveNotes", ["film": film, "notes": notes]) }

    // MARK: Changes

    /// First the steps in the film's storage, if it is in one, and when they have worked, the library.
    private struct Plan: Decodable {
        var steps: [Storage.Step]
        /// Only the engine knows what is in it.
        var change: String
    }

    private func change(_ film: Film, _ what: String, _ details: [String: any Encodable] = [:], on storage: Storage?,
                        progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> Film {
        guard film.place == .mac || storage != nil else { throw LibraryError.noStorage }
        let plan: Plan = try ask(what, details.merging(["id": film.id]) { $1 })
        defer { plan.steps.forEach { $0.clear() } }
        if let storage { try await storage.run(plan.steps, progress: progress) }
        return try ask("finish", ["change": plan.change])
    }

    /// Remembers how to find the original of a film, until its other qualities are made.
    public func promise(_ film: Film, original: Data) throws {
        let _: Nothing = try Engine.ask("promise", ["library": number, "film": film], original)
    }

    /// Films that lack qualities.
    public var promised: [Film] { (try? ask("promised")) ?? [] }

    public func claim(_ film: Film) -> Claim? { try? ask("claim", ["film": film]) }

    /// New qualities join a film, from `folder`. Without any, the film stays as it is.
    public func grow(_ film: Film, _ more: [Rendition], from folder: URL, on storage: Storage?) async throws {
        _ = try await change(film, "grow", ["renditions": more, "folder": folder.path], on: storage)
    }

    /// Writes a new page for a film that is already online. The video files stay as they are.
    public func change(_ film: Film, access: Access, on storage: Storage?) async throws -> Film {
        try await change(film, "openFor", ["access": access], on: storage)
    }

    /// Offers a file next to the film. On this Mac it is a copy that shares its space with the original where the disk can do that.
    public func offer(_ file: URL, with film: Film, on storage: Storage?, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> Film {
        try await change(film, "offer", ["file": file.path], on: storage, progress: progress)
    }

    public func withdraw(_ download: Download, from film: Film, on storage: Storage?) async throws -> Film {
        try await change(film, "withdraw", ["download": download.id], on: storage)
    }

    /// Takes the film offline, page first, then forgets it.
    public func remove(_ film: Film, from storage: Storage?) async throws { _ = try await change(film, "remove", on: storage) }
}

/// The engine's answer when there is nothing to say.
struct Nothing: Decodable { init(from decoder: any Decoder) throws {} }
