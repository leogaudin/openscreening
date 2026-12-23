import CryptoKit
import Foundation
import Testing
@testable import ScreeningKit

private let details = Details(title: "Zanzibar 1964", by: "", note: "", duration: 1, width: 16, height: 9, frameRate: 25, asksForNotes: true, poster: Data([1]), captions: [],
                              renditions: [Rendition(file: "1080.bin", width: 16, height: 9, codecs: "", peak: 1, average: 1, header: Data(), pieces: [.init(offset: 0, length: 1000, duration: 1)])])

private struct Shelf {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString), video = Vault.random(1000)
    let library: Library, ready: Prepared

    init() throws {
        library = try Library(folder: folder.appending(path: "library"), secrets: ShortMemory())
        ready = Prepared(slug: "abcdefgh2345", folder: folder, vault: try Vault(), details: details)
        try video.write(to: folder.appending(path: "1080.bin"))
    }

    func host(_ access: Access, at page: String = "https://relay.test/mac/abcdefgh2345") throws -> Film { try library.host(ready, access: access, page: URL(string: page)!) }

    func file(_ size: Int, named name: String = "Final cut.mov") throws -> (URL, Data) {
        let url = folder.appending(path: name), data = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })
        try data.write(to: url)
        return (url, data)
    }

    /// Opens a download the way the page does.
    func open(_ download: Download, _ read: (Range<Int>) async throws -> Data) async throws -> Data {
        var all = Data()
        for i in 0..<download.chunks {
            let start = i * Download.sealed
            let box = try AES.GCM.SealedBox(combined: try await read(start..<min(start + Download.sealed, Download.sealedSize(download.size))))
            all += try AES.GCM.open(box, using: ready.vault.downloads, authenticating: Data("\(download.id) \(i)".utf8))
        }
        return all
    }
}

@Suite struct RelayTests {
    @Test func theShelfHasOnlyLockedFilesOfItsFilms() async throws {
        let shelf = try Shelf(), film = try shelf.host(.link), library = shelf.library
        defer { try? FileManager.default.removeItem(at: shelf.folder) }
        #expect(film.place == .mac && library.link(film).absoluteString == "https://relay.test/mac/abcdefgh2345#" + shelf.ready.vault.master.base64URL)
        let page = try #require(library.find("film.json", of: film.slug)), text = String(decoding: try page.read(0..<page.size), as: UTF8.self)
        #expect(text.contains("\"details\"") && !text.contains("Zanzibar") && !text.contains("\"key\""))
        #expect(!text.contains(shelf.ready.vault.master.base64EncodedString()) && !text.contains(shelf.ready.vault.master.base64URL))
        #expect(try library.find("1080.bin", of: film.slug)?.read(10..<20) == shelf.video[10..<20])
        for (file, slug) in [("../library.json", film.slug), ("..", film.slug), (".hidden", film.slug), ("720.bin", film.slug), ("1080.bin", "other"), ("library.json", "")] {
            #expect(library.find(file, of: slug) == nil, "\(file) \(slug)")
        }
        try await library.remove(film, from: nil)
        #expect(library.find("1080.bin", of: film.slug) == nil && library.films.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: shelf.folder.appending(path: "library/abcdefgh2345.files").path))
    }

    @Test func filmsGetNewLinksWithAnotherRelay() throws {
        let shelf = try Shelf(), film = try shelf.host(.link), secret = "#" + shelf.ready.vault.master.base64URL
        defer { try? FileManager.default.removeItem(at: shelf.folder) }
        try shelf.library.move { URL(string: "https://own.test/me/" + $0)! }
        let moved = try #require(shelf.library.films.first)
        #expect(moved.id == film.id && shelf.library.link(moved).absoluteString == "https://own.test/me/abcdefgh2345" + secret)
        #expect(try Library(folder: shelf.folder.appending(path: "library"), secrets: ShortMemory()).films == [moved])
    }

    @Test func onlyAFilmForAnyoneTellsTheRelayItsKeyTitleAndCover() async throws {
        let shelf = try Shelf(), library = shelf.library
        defer { try? FileManager.default.removeItem(at: shelf.folder) }
        func page(_ film: Film) throws -> Envelope {
            let page = try #require(library.find("film.json", of: film.slug))
            return try JSONDecoder().decode(Envelope.self, from: page.read(0..<page.size))
        }
        let film = try await library.change(shelf.host(.link), access: .open, on: nil), open = try page(film)
        #expect(open.key == shelf.ready.vault.master && open.title == shelf.ready.details.title)
        #expect(library.find("cover.jpg", of: film.slug)?.size == shelf.ready.details.poster.count)
        #expect(library.link(film) == film.page)
        for access in [Access.link, .password("four short words")] {
            let closed = try page(await library.change(film, access: access, on: nil))
            #expect(closed.key == nil && closed.title == nil && closed.note == nil)
            #expect(library.find("cover.jpg", of: film.slug) == nil)
        }
    }

    @Test(arguments: [0, 1, Download.chunk, Download.chunk + 1, 3 * Download.chunk - 5]) func downloadsAreLockedAndComeBackWhole(size: Int) async throws {
        let shelf = try Shelf(), (url, data) = try shelf.file(size)
        defer { try? FileManager.default.removeItem(at: shelf.folder) }
        var film = try await shelf.library.offer(url, with: try shelf.host(.password("four short words")), on: nil)
        // The original may go: viewers get the copy.
        try FileManager.default.removeItem(at: url)
        let download = try #require(shelf.library.downloads(film).first)
        #expect(download.name == "Final cut.mov" && download.size == size && film.kind == .password)
        let shelved = try #require(shelf.library.find(download.id, of: film.slug))
        #expect(shelved.size == Download.sealedSize(size))
        #expect(try await shelf.open(download) { try shelved.read($0) } == data)
        if size > 0 { #expect(throws: LibraryError.badRange) { try shelved.read(1..<2) } }
        film = try await shelf.library.withdraw(download, from: film, on: nil)
        #expect(shelf.library.downloads(film).isEmpty && shelf.library.find(download.id, of: film.slug) == nil)
        #expect(film.bytes == shelf.ready.bytes && film.kind == .password)
    }

    @Test func chunksCantBeSwapped() throws {
        let vault = try Vault(), box = try AES.GCM.SealedBox(combined: vault.sealChunk(Data([1, 2, 3]), of: "d-a", at: 0))
        #expect(try AES.GCM.open(box, using: vault.downloads, authenticating: Data("d-a 0".utf8)) == Data([1, 2, 3]))
        for place in ["d-a 1", "d-b 0"] { #expect(throws: (any Error).self) { try AES.GCM.open(box, using: vault.downloads, authenticating: Data(place.utf8)) } }
    }

    @Test func rangesStayInsideTheFile() {
        #expect(Relay.range("bytes=0-99", of: 1000) == 0..<100)
        #expect(Relay.range("bytes=900-", of: 1000) == 900..<1000)
        #expect(Relay.range("bytes=900-5000", of: 1000) == 900..<1000)
        #expect(Relay.range(nil, of: 1000) == 0..<1000)
        #expect(Relay.range("bytes=0-", of: 5 << 30) == 0..<Relay.most)
        for (text, size) in [("bytes=1000-", 1000), ("bytes=5-2", 1000), ("bytes=-5", 1000), ("bytes=99999999999999999999-", 1000)] { #expect(Relay.range(text, of: size) == nil, "\(text)") }
        #expect(Relay.range(nil, of: Relay.most + 1) == nil)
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
        let e = ProcessInfo.processInfo.environment, relay = Relay(address: URL(string: e["RELAY_URL"]!)!, secret: Relay.newSecret(), key: e["RELAY_KEY"]), account = try await relay.account()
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
        #expect(try await shelf.open(download) { try await get(".files/\(download.id)", $0).0 } == data)
        let sent = await seen.bytes
        #expect(sent > 9_000_000 && sent < 9_100_000)
        if let before = account.left, let left = try await relay.account().left { #expect(sent == before - left) }

        showing.cancel()
        await showing.value
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await get("").1 == 503)
        await #expect(throws: Relay.Failure(status: 403, code: "signature")) { try await relay.buy("not.a.purchase") }
        await #expect(throws: Relay.Failure.self) { try await Relay(address: relay.address.appending(path: "nothing"), secret: Relay.newSecret()).account() }
    }
}
