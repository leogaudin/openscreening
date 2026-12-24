import CommonCrypto
import CryptoKit
import Foundation
import Testing
@testable import ScreeningKit

private let details = Details(title: "Zanzibar 1964", by: "", note: "", duration: 1, width: 16, height: 9, frameRate: 25, asksForNotes: true, poster: Data([1]), captions: [],
                              renditions: [Rendition(file: "1080.bin", width: 16, height: 9, codecs: "", peak: 1, average: 1, header: Data(), pieces: [.init(offset: 0, length: 1000, duration: 1)])])

private struct Shelf {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString), video = Data((0..<1000).map { _ in UInt8.random(in: 0...255) })
    let library: Library, ready: Prepared

    init() throws {
        library = try Library(folder: folder.appending(path: "library"), secrets: ShortMemory())
        ready = Prepared(slug: "abcdefgh2345", folder: folder, master: try Studio.newKey(), details: details)
        try video.write(to: folder.appending(path: "1080.bin"))
    }

    func host(_ access: Access, at page: String = "https://relay.test/mac/abcdefgh2345") throws -> Film { try library.host(ready, access: access, page: URL(string: page)!) }

    func file(_ size: Int, named name: String = "Final cut.mov") throws -> (URL, Data) {
        let url = folder.appending(path: name), data = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })
        try data.write(to: url)
        return (url, data)
    }

    /// Opens a download piece by piece, as the page does.
    func open(_ download: Download, size: Int, _ read: (Range<Int>) async throws -> Data) async throws -> Data {
        var all = Data(), at = 0, index = 0
        while at < size {
            let end = min(at + (4 << 20) + 28, size)
            all += try Opener(master: ready.master).chunk(await read(at..<end), of: download.id, at: index)
            (at, index) = (end, index + 1)
        }
        return all
    }

    func page() throws -> Page {
        let page = try #require(library.find("film.json", of: ready.slug))
        return try JSONDecoder().decode(Page.self, from: page.read(0..<page.size))
    }
}

@Suite struct RelayTests {
    @Test func aFilmCanBeShownMovedAndRemoved() async throws {
        let shelf = try Shelf(), film = try shelf.host(.link), library = shelf.library
        defer { try? FileManager.default.removeItem(at: shelf.folder) }
        let secret = shelf.ready.master.base64EncodedString().replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
        #expect(film.place == .mac && library.films == [film] && library.poster(film) == Data([1]))
        #expect(library.link(film).absoluteString == "https://relay.test/mac/abcdefgh2345#" + secret)
        #expect(try library.find("1080.bin", of: film.slug)?.read(10..<20) == shelf.video[10..<20])
        #expect(library.find("../library.json", of: film.slug) == nil && library.find("1080.bin", of: "other") == nil)
        try library.move(to: URL(string: "https://own.test/me")!)
        #expect(library.link(library.films[0]).absoluteString == "https://own.test/me/abcdefgh2345#" + secret)

        // The next start of the app finds the same, but the keys are only in the keychain.
        let again = try Library(folder: shelf.folder.appending(path: "library"), secrets: ShortMemory())
        #expect(again.films == library.films && again.link(again.films[0]).fragment() == nil)
        let notes = Note.parse("0:01 a")
        try library.save(notes, for: film)
        #expect(again.notes(film) == notes)
        try await library.remove(film, from: nil)
        #expect(library.films.isEmpty && library.find("1080.bin", of: film.slug) == nil)
    }

    @Test func everyoneOrOnlyWithThePassword() async throws {
        let shelf = try Shelf()
        defer { try? FileManager.default.removeItem(at: shelf.folder) }
        let open = try await shelf.library.change(shelf.host(.link), access: .open, on: nil)
        #expect(try open.kind == .open && shelf.page().key == shelf.ready.master && shelf.page().title == "Zanzibar 1964")
        let film = try await shelf.library.change(open, access: .password("café crème"), on: nil), page = try shelf.page(), lock = try #require(page.lock)
        #expect(film.kind == .password && shelf.library.films == [film] && page.key == nil && page.title == nil && shelf.library.link(film) == film.page)
        let key = SymmetricKey(data: stretch("cafe\u{301} cre\u{300}me".precomposedStringWithCompatibilityMapping, lock.salt, lock.rounds))
        #expect(try AES.GCM.open(AES.GCM.SealedBox(combined: lock.sealed), using: key) == shelf.ready.master && lock.rounds >= 600_000)
    }

    private func stretch(_ password: String, _ salt: Data, _ rounds: Int) -> Data {
        var out = Data(count: 32)
        let status = out.withUnsafeMutableBytes { o in salt.withUnsafeBytes { s in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password, password.utf8.count, s.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                 CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(rounds), o.bindMemory(to: UInt8.self).baseAddress, 32)
        } }
        #expect(status == kCCSuccess)
        return out
    }

    @Test func downloadsAreLockedAndComeBackWhole() async throws {
        let shelf = try Shelf(), (url, data) = try shelf.file(9_000_000)
        defer { try? FileManager.default.removeItem(at: shelf.folder) }
        let film = try await shelf.library.offer(url, with: try shelf.host(.link), on: nil), download = try #require(shelf.library.downloads(film).first)
        let shelved = try #require(shelf.library.find(download.id, of: film.slug))
        #expect(download.name == "Final cut.mov" && film.bytes == 9_001_000 && shelved.size > data.count)
        #expect(try await shelf.open(download, size: shelved.size) { try shelved.read($0) } == data)
        #expect(throws: EngineError.self) { try shelved.read(1..<2) }
        #expect(try await shelf.library.downloads(shelf.library.withdraw(download, from: film, on: nil)).isEmpty)
    }

    @Test func aFilmInAStorageNeedsIt() async throws {
        let shelf = try Shelf(), film = try shelf.library.add(shelf.ready, access: .link, page: URL(string: "https://films.test/abcdefgh2345")!)
        defer { try? FileManager.default.removeItem(at: shelf.folder) }
        await #expect(throws: LibraryError.noStorage) { try await shelf.library.remove(film, from: nil) }
        #expect(shelf.library.films == [film])
    }
}

/// Against a real relay, when RELAY_URL is set: `make relay` starts one.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["RELAY_URL"] != nil), .timeLimit(.minutes(2))) struct LiveRelayTests {
    private actor Seen {
        var states: [Relay.State] = [], bytes = 0
        func add(_ state: Relay.State) { states.append(state) }
        func add(_ n: Int) { bytes += n }
    }

    @Test func aFilmGoesFromThisMacToAViewer() async throws {
        let e = ProcessInfo.processInfo.environment, relay = Relay(address: URL(string: e["RELAY_URL"]!)!, secret: try Relay.newSecret(), key: e["RELAY_KEY"]), account = try await relay.account()
        let shelf = try Shelf(), (url, data) = try shelf.file(9_000_000), seen = Seen()
        defer { try? FileManager.default.removeItem(at: shelf.folder) }
        let film = try await shelf.library.offer(url, with: try shelf.host(.link, at: relay.page(shelf.ready.slug, of: account).absoluteString), on: nil)
        let showing = Task { await relay.run(find: shelf.library.find, sent: { _, n in Task { await seen.add(n) } }, state: { s in Task { await seen.add(s) } }) }
        while await !seen.states.contains(.online) { try await Task.sleep(for: .milliseconds(20)) }

        func get(_ path: String, _ range: Range<Int>? = nil) async throws -> (Data, Int) {
            var request = URLRequest(url: URL(string: film.page.absoluteString + path)!, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
            if let range { request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "range") }
            let (data, response) = try await URLSession.shared.data(for: request)
            return (data, (response as! HTTPURLResponse).statusCode)
        }
        let (page, status) = try await get("")
        #expect(status == 200 && String(decoding: page, as: UTF8.self).contains("abcdefgh2345.files") && !String(decoding: page, as: UTF8.self).contains("Zanzibar"))
        #expect(try await get(".files/1080.bin", 100..<900) == (shelf.video[100..<900], 206))
        #expect(try await get(".files/720.bin").1 == 404)
        let download = try #require(shelf.library.downloads(film).first)
        let size = try #require(shelf.library.find(download.id, of: film.slug)).size
        #expect(try await shelf.open(download, size: size) { try await get(".files/\(download.id)", $0).0 } == data)
        let sent = await seen.bytes
        #expect(sent > 9_000_000 && sent < 9_100_000)
        if let before = account.left, let left = try await relay.account().left { #expect(sent == before - left) }

        showing.cancel()
        await showing.value
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await get("").1 == 503)
        await #expect(throws: Relay.Failure(status: 403, code: "signature")) { try await relay.buy("not.a.purchase") }
        await #expect(throws: Relay.Failure.self) { try await Relay(address: relay.address.appending(path: "nothing"), secret: try Relay.newSecret()).account() }
    }
}

/// A relay that breaks the line a moment after it was asked for a sign of life: with a reset, as when a network goes away.
private func breakingRelay() throws -> (socket: Int32, address: URL) {
    let server = socket(AF_INET, SOCK_STREAM, 0)
    var address = sockaddr_in(sin_len: 16, sin_family: sa_family_t(AF_INET), sin_port: 0, sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0)), size: socklen_t = 16
    let isOpen = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(server, $0, 16) == 0 && listen(server, 50) == 0 && getsockname(server, $0, &size) == 0 }
    }
    try #require(isOpen)
    Thread.detachNewThread {
        while case let line = accept(server, nil, nil), line >= 0 {
            Thread.detachNewThread {
                var bytes = [UInt8](repeating: 0, count: 9000), now = linger(l_onoff: 1, l_linger: 0)
                let request = String(decoding: bytes[..<max(0, read(line, &bytes, 9000))], as: UTF8.self)
                let key = request.firstMatch(of: /(?i)sec-websocket-key: (\S+)/)?.1 ?? ""
                let accepted = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
                let answer = Array("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accepted)\r\n\r\n".utf8)
                _ = write(line, answer, answer.count)
                _ = read(line, &bytes, 9000)
                usleep(5000)
                setsockopt(line, SOL_SOCKET, SO_LINGER, &now, 8)
                close(line)
            }
        }
    }
    return (server, URL(string: "ws://127.0.0.1:\(UInt16(bigEndian: address.sin_port))")!)
}

@Test func aLineThatBreaksWhileItIsClosedIsNoTrouble() async throws {
    let relay = try breakingRelay()
    defer { close(relay.socket) }
    await withTaskGroup { group in
        for i in 0..<600 {
            group.addTask {
                let line = URLSession.shared.webSocketTask(with: relay.address)
                line.resume()
                line.receive { _ in }
                await #expect(throws: (any Error).self) { try await line.ping(within: .microseconds(4000 + i * 10)) }
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}
