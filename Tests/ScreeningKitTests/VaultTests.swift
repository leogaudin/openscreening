import CryptoKit
import Foundation
import Testing
@testable import ScreeningKit

@Suite struct VaultTests {
    @Test func piecesComeBackAndNeverLookAlike() throws {
        let vault = try Vault()
        let piece = Data(repeating: 7, count: 100_000)
        let a = try vault.sealPiece(piece, rendition: 0, piece: 1)
        #expect(try vault.openPiece(a, rendition: 0, piece: 1) == piece)
        #expect(try a != vault.sealPiece(piece, rendition: 0, piece: 2))
        #expect(try a != vault.sealPiece(piece, rendition: 1, piece: 1))
        #expect(try a != Vault().sealPiece(piece, rendition: 0, piece: 1))
        #expect(a.count % 16 == 0)
    }

    @Test func detailsDetectTampering() throws {
        let vault = try Vault()
        var box = try vault.sealDetails(Data("Secret title".utf8))
        #expect(try vault.openDetails(box) == Data("Secret title".utf8))
        box[20] ^= 1
        #expect(throws: (any Error).self) { try vault.openDetails(box) }
    }

    @Test func onlyTheRightPasswordOpens() throws {
        let master = Vault.random(32)
        let lock = try Lock(master: master, password: "café crème", rounds: 1000)
        #expect(try lock.open("café crème") == master)
        // The same letters typed on another keyboard: e + combining accent.
        #expect(try lock.open("cafe\u{301} cre\u{300}me") == master)
        #expect(throws: VaultError.self) { try lock.open("cafe creme") }
        #expect(Lock.rounds >= 600_000)
    }

    /// RFC 7914, section 11.
    @Test func passwordKeyMatchesTheStandard() throws {
        let key = try Lock.key("passwd", Data("salt".utf8), 1)
        #expect(key.withUnsafeBytes { Storage.hex($0) } == "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc")
    }

    @Test func linkTextIsSafeInAnAddress() {
        for _ in 0..<50 {
            let key = Vault.random(32)
            #expect(Data(base64URL: key.base64URL) == key)
            #expect(key.base64URL.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        }
    }
}
