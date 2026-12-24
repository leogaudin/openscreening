import CommonCrypto
import CryptoKit
import Foundation
import OpenScreeningEngine

/// What the engine says when something goes wrong.
public struct EngineError: LocalizedError, Codable, Equatable {
    public var code: String
    public var message: String
    public var errorDescription: String? { message }
}

/// The Rust engine that every system shares. It does everything except the network, the film formats and the encryption,
/// which are Apple's here. See engine/src/ffi.rs.
enum Engine {
    static func ask<Answer: Decodable>(_ what: String, _ details: [String: any Encodable] = [:], _ blob: Data = Data()) throws -> Answer {
        try JSONDecoder().decode(Answer.self, from: bytes(what, details, blob))
    }

    static func text(_ what: String, _ details: [String: any Encodable] = [:]) throws -> String { String(decoding: try bytes(what, details), as: UTF8.self) }

    static func bytes(_ what: String, _ details: [String: any Encodable] = [:], _ blob: Data = Data()) throws -> Data {
        _ = isReady
        let request = try JSONEncoder().encode(Request(what: what, details: details))
        return try take(request.bytes { request, count in blob.bytes { screening_call(request, count, $0, $1) } })
    }

    static func open(_ folder: URL, _ secrets: any Secrets) throws -> UInt32 {
        _ = isReady
        let secrets = screening_secrets(
            context: Unmanaged.passRetained(Kept(secrets)).toOpaque(),
            save: { context, name, count, data, dataCount in
                (try? Kept.at(context).save(Data(bytes: data, count: dataCount), for: String(name, count))) != nil
            },
            load: { context, name, count, out, room in
                guard let data = Kept.at(context).load(String(name, count)), data.count <= room else { return 0 }
                data.copyBytes(to: out, count: data.count)
                return data.count
            },
            remove: { context, name, count in Kept.at(context).remove(String(name, count)) },
            release: { Unmanaged<Kept>.fromOpaque($0!).release() })
        return try JSONDecoder().decode(UInt32.self, from: take(Data(folder.path.utf8).bytes { screening_open($0, $1, secrets) }))
    }

    static func close(_ library: UInt32) { screening_close(library) }

    private static func take(_ reply: screening_reply) throws -> Data {
        defer { screening_free(reply) }
        let data = Data(bytes: reply.bytes, count: reply.count)
        guard reply.ok else { throw try JSONDecoder().decode(EngineError.self, from: data) }
        return data
    }

    private struct Request: Encodable {
        struct Name: CodingKey {
            var stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }

        var what: String
        var details: [String: any Encodable]

        func encode(to encoder: any Swift.Encoder) throws {
            var fields = encoder.container(keyedBy: Name.self)
            try fields.encode(what, forKey: Name(stringValue: "do"))
            for (name, value) in details { try fields.encode(value, forKey: Name(stringValue: name)) }
        }
    }

    private final class Kept {
        let secrets: any Secrets
        init(_ secrets: any Secrets) { self.secrets = secrets }
        static func at(_ context: UnsafeMutableRawPointer?) -> any Secrets { Unmanaged<Kept>.fromOpaque(context!).takeUnretainedValue().secrets }
    }

    // MARK: Apple's encryption, for the engine

    private static let isReady: Bool = {
        screening_lend(screening_system(
            random: { SecRandomCopyBytes(kSecRandomDefault, $1, $0) == errSecSuccess },
            sha256: { data, count, out in write(SHA256.hash(data: UnsafeRawBufferPointer(start: data, count: count)), to: out) },
            hmac: { key, keyCount, data, count, out in
                write(HMAC<SHA256>.authenticationCode(for: Data(bytes: data, count: count), using: SymmetricKey(data: Data(bytes: key, count: keyCount))), to: out)
            },
            stretch: { password, passwordCount, salt, saltCount, rounds, out in
                password.withMemoryRebound(to: CChar.self, capacity: passwordCount) {
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), $0, passwordCount, salt, saltCount, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds, out, 32)
                } == kCCSuccess
            },
            cbc_seal: { key, start, data, count, out in
                var used = 0
                let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding), key, 16, start, data, count, out, count + 16, &used)
                return status == kCCSuccess ? used : 0
            },
            gcm_seal: { key, nonce, data, count, about, aboutCount, out in
                guard let nonce = try? AES.GCM.Nonce(data: Data(bytes: nonce, count: 12)),
                      let box = try? AES.GCM.seal(Data(bytes: data, count: count), using: SymmetricKey(data: Data(bytes: key, count: 32)), nonce: nonce, authenticating: Data(bytes: about, count: aboutCount))
                else { return false }
                write(box.ciphertext, to: out)
                write(box.tag, to: out + count)
                return true
            }))
        return true
    }()

    private static func write(_ bytes: some Sequence<UInt8>, to out: UnsafeMutablePointer<UInt8>) {
        _ = UnsafeMutableRawBufferPointer(start: out, count: .max).initializeMemory(as: UInt8.self, from: bytes)
    }
}

extension Data {
    fileprivate func bytes<Result>(_ work: (UnsafePointer<UInt8>?, Int) throws -> Result) rethrows -> Result {
        try withUnsafeBytes { try work($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
    }
}

extension String {
    fileprivate init(_ bytes: UnsafePointer<UInt8>, _ count: Int) { self.init(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self) }
}
