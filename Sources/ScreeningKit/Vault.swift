import CommonCrypto
import CryptoKit
import Foundation

public enum VaultError: LocalizedError {
    case badKey, failed(Int32), wrongPassword

    public var errorDescription: String? {
        switch self {
        case .badKey: "The key has the wrong length."
        case .failed(let status): "Encryption failed (\(status))."
        case .wrongPassword: "That password does not open this film."
        }
    }
}

/// The two secrets of a film, both derived from one random 32-byte master key.
///
/// Video pieces use AES-128-CBC because that is what HLS players can decrypt. Everything else (title, poster,
/// captions, list of pieces) uses AES-256-GCM, which also detects tampering.
public struct Vault: Sendable {
    public let master: Data
    let video: Data
    let details: SymmetricKey
    let downloads: SymmetricKey

    public init(master: Data = Vault.random(32)) throws {
        guard master.count == 32 else { throw VaultError.badKey }
        self.master = master
        let key = SymmetricKey(data: master)
        func derive(_ use: String, _ count: Int) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: key, info: Data(use.utf8), outputByteCount: count)
        }
        video = derive("openscreening video v1", 16).withUnsafeBytes { Data($0) }
        details = derive("openscreening details v1", 32)
        downloads = derive("openscreening downloads v1", 32)
    }

    public static func random(_ count: Int) -> Data {
        SymmetricKey(size: SymmetricKeySize(bitCount: count * 8)).withUnsafeBytes { Data($0) }
    }

    /// Every piece of every quality gets its own start value, so equal pieces never look equal.
    static func iv(rendition: Int, piece: Int) -> Data {
        var d = Data(count: 8)
        withUnsafeBytes(of: UInt32(rendition).bigEndian) { d.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(piece).bigEndian) { d.append(contentsOf: $0) }
        return d
    }

    public func sealPiece(_ data: Data, rendition: Int, piece: Int) throws -> Data {
        try crypt(CCOperation(kCCEncrypt), data, iv: Self.iv(rendition: rendition, piece: piece))
    }

    public func openPiece(_ data: Data, rendition: Int, piece: Int) throws -> Data {
        try crypt(CCOperation(kCCDecrypt), data, iv: Self.iv(rendition: rendition, piece: piece))
    }

    private func crypt(_ op: CCOperation, _ data: Data, iv: Data) throws -> Data {
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var used = 0
        let room = out.count
        let status = out.withUnsafeMutableBytes { o in
            data.withUnsafeBytes { d in
                iv.withUnsafeBytes { i in
                    video.withUnsafeBytes { k in
                        CCCrypt(op, CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding), k.baseAddress, 16,
                                i.baseAddress, d.baseAddress, data.count, o.baseAddress, room, &used)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw VaultError.failed(status) }
        return out.prefix(used)
    }

    /// Nonce, then ciphertext, then tag: the order WebCrypto expects after the nonce.
    public func sealDetails(_ data: Data) throws -> Data {
        try AES.GCM.seal(data, using: details).combined!
    }

    public func openDetails(_ data: Data) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: details)
    }

    /// Each chunk is tied to its file and its place, so that nobody can swap them.
    public func sealChunk(_ data: Data, of file: String, at index: Int) throws -> Data {
        try AES.GCM.seal(data, using: downloads, authenticating: Data("\(file) \(index)".utf8)).combined!
    }
}

/// The master key, locked with a password. Safe to store next to the film.
public struct Lock: Codable, Sendable, Equatable {
    public var salt: Data
    public var rounds: Int
    public var sealed: Data

    public static let rounds = 600_000

    public init(master: Data, password: String, rounds: Int = Lock.rounds) throws {
        salt = Vault.random(16)
        self.rounds = rounds
        sealed = try AES.GCM.seal(master, using: Self.key(password, salt, rounds)).combined!
    }

    public func open(_ password: String) throws -> Data {
        do {
            return try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: Self.key(password, salt, rounds))
        } catch is CryptoKitError {
            throw VaultError.wrongPassword
        }
    }

    static func key(_ password: String, _ salt: Data, _ rounds: Int) throws -> SymmetricKey {
        let words = Array(password.precomposedStringWithCompatibilityMapping.utf8)
        var out = Data(count: 32)
        let status = out.withUnsafeMutableBytes { o in
            salt.withUnsafeBytes { s in
                words.withUnsafeBytes { p in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2), p.bindMemory(to: CChar.self).baseAddress, words.count,
                        s.bindMemory(to: UInt8.self).baseAddress, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        UInt32(rounds), o.bindMemory(to: UInt8.self).baseAddress, 32)
                }
            }
        }
        guard status == kCCSuccess else { throw VaultError.failed(status) }
        return SymmetricKey(data: out)
    }
}

/// How the key of a film travels: what is left of `Access` once the password has done its work.
enum Door: Sendable {
    case open, link, lock(Lock)

    init(_ access: Access, vault: Vault) throws {
        switch access {
        case .open: self = .open
        case .link: self = .link
        case .password(let password): self = .lock(try Lock(master: vault.master, password: password))
        }
    }
}

extension Data {
    public var base64URL: String {
        base64EncodedString().replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
    }

    public init?(base64URL s: String) {
        let plain = s.replacing("-", with: "+").replacing("_", with: "/")
        self.init(base64Encoded: plain + String(repeating: "=", count: (4 - plain.count % 4) % 4))
    }
}
