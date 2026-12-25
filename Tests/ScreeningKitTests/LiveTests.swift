import Foundation
import Testing
@testable import ScreeningKit

private let environment = ProcessInfo.processInfo.environment

/// Against a real storage, when the S3_ variables are set.
@Suite(.serialized, .enabled(if: environment["S3_ENDPOINT"] != nil), .timeLimit(.minutes(2))) struct LiveTests {
    let storage: Storage

    init() throws {
        let set = { (name: String) in try #require(environment[name]) }
        storage = Storage(endpoint: try #require(URL(string: set("S3_ENDPOINT"))), region: environment["S3_REGION"] ?? "auto", bucket: try set("S3_BUCKET"), accessKey: try set("S3_ACCESS_KEY"),
                          secretKey: try set("S3_SECRET_KEY"), sessionToken: environment["S3_SESSION_TOKEN"], publicBase: try #require(URL(string: set("PUBLIC_URL"))))
    }

    private func modified(_ key: String) async throws -> String? {
        let request = URLRequest(url: storage.link(key), cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        let (_, response) = try await URLSession.shared.data(for: request)
        let http = response as! HTTPURLResponse
        return http.statusCode == 200 ? http.value(forHTTPHeaderField: "last-modified") : nil
    }

    @Test func theStorageCanBeUsed() async throws { try await storage.check() }

    @Test func aSecondTrySendsOnlyWhatIsMissing() async throws {
        let film = try await clip(seconds: 2, width: 1280, height: 720)
        let folder = URL.temporaryDirectory.appending(path: "live-\(UUID().uuidString)")
        defer { for url in [film, folder] { try? FileManager.default.removeItem(at: url) } }
        let ready = try await Studio().prepare(Original(film), title: "Zanzibar 1964", into: folder)
        let keys: [String] = ready.details.renditions.map { "\(ready.slug).files/\($0.file)" }
        try #require(keys.count == 2)

        _ = try await Studio.upload(ready, access: .link, to: storage)
        let before = try await modified(keys[0])
        try await storage.delete(keys[1])
        try await Task.sleep(for: .seconds(1.5))
        _ = try await Studio.upload(ready, access: .link, to: storage)
        #expect(try await modified(keys[0]) == before)
        #expect(try await modified(keys[1]) != nil)

        // The same film in the library: change who can watch, then take it offline.
        let library = try Library(folder: folder.appending(path: "library"), secrets: ShortMemory())
        let online = try library.add(ready, access: .link, page: storage.link(ready.slug))
        try await Task.sleep(for: .seconds(1.5))
        let changed = try await library.change(online, access: .password("four short words"), on: storage)
        #expect(changed.kind == .password && library.link(changed).fragment() == nil)
        #expect(try await modified(keys[0]) == before)
        let page = String(decoding: try await URLSession.shared.data(from: storage.link(ready.slug)).0, as: UTF8.self)
        #expect(page.contains("\"lock\"") && !page.contains("Zanzibar"))

        // Open to everyone, chat apps get the title and the cover. Closed again, both are gone.
        let cover = "\(ready.slug).files/cover.jpg", body = { String(decoding: try await URLSession.shared.data(from: storage.link(ready.slug)).0, as: UTF8.self) }
        let open = try await library.change(changed, access: .open, on: storage)
        #expect(try await body().contains("og:title\" content=\"Zanzibar 1964\""))
        #expect(try await modified(cover) != nil)
        _ = try await library.change(open, access: .link, on: storage)
        #expect(try await !body().contains("Zanzibar"))
        #expect(try await modified(cover) == nil)

        try await library.remove(changed, from: storage)
        #expect(try await storage.list(ready.slug).isEmpty)
        #expect(library.films.isEmpty)
    }
}
