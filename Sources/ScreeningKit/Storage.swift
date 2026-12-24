import Foundation

/// Any storage that speaks the S3 protocol: Cloudflare R2, Amazon S3, Backblaze B2, Garage, MinIO and others.
public struct Storage: Encodable, Sendable {
    public var endpoint: URL
    public var region: String
    public var bucket: String
    public var accessKey: String
    public var secretKey: String
    /// Only for temporary keys.
    public var sessionToken: String?
    /// Where viewers reach the bucket, for example `https://films.example.com`.
    public var publicBase: URL

    public init(endpoint: URL, region: String, bucket: String, accessKey: String, secretKey: String, sessionToken: String? = nil, publicBase: URL) {
        (self.endpoint, self.region, self.bucket) = (endpoint, region, bucket)
        (self.accessKey, self.secretKey, self.sessionToken, self.publicBase) = (accessKey, secretKey, sessionToken, publicBase)
    }

    /// Something to do in a storage. The engine says what, see engine/src/storage.rs.
    struct Step: Decodable {
        enum What: String, Decodable { case put, putFile, delete, deleteAll }
        var what: What
        var key: String?, headers: [String: String]?, body: Data?
        var path: String?, size: Int?, temporary: Bool?
        var prefix: String?

        enum CodingKeys: String, CodingKey { case what = "do", key, headers, body, path, size, temporary, prefix }

        /// A temporary file goes away afterwards, whether it worked or not.
        func clear() { if let path, temporary == true { try? FileManager.default.removeItem(atPath: path) } }
    }

    static let partSize = 16 << 20, atOnce = 4

    /// Does the steps in their order. Files in `there` that have the right size already are not sent again.
    func run(_ steps: [Step], skipping there: [String: Int] = [:], progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        let sent = Counter(total: steps.reduce(0) { $0 + ($1.size ?? 0) }, report: progress)
        for step in steps {
            let key = step.key ?? ""
            switch step.what {
            case .put: _ = try await send("PUT", key, headers: step.headers ?? [:], body: step.body ?? Data())
            case .putFile where there[key] == step.size: sent.add(step.size ?? 0)
            case .putFile: try await put(file: URL(filePath: step.path ?? ""), key: key, headers: step.headers ?? [:], sent: sent.add)
            case .delete: try await delete(key)
            case .deleteAll: for key in try await list(step.prefix ?? "").keys { try await delete(key) }
            }
        }
    }

    /// Uploads a file in parts, so a dropped connection costs one part and not the whole film.
    private func put(file: URL, key: String, headers: [String: String], sent: @escaping @Sendable (Int) -> Void) async throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let size = Int(try handle.seekToEnd())
        try handle.seek(toOffset: 0)
        if size <= Self.partSize {
            _ = try await send("PUT", key, headers: headers, body: try handle.readToEnd() ?? Data())
            return sent(size)
        }
        let begun = try await send("POST", key, query: ["uploads": ""], headers: headers)
        guard let upload: String = try Engine.ask("tag", ["name": "UploadId"], begun.body) else { throw try Self.trouble(200, begun.body) }
        do {
            let tags = try await withThrowingTaskGroup(of: (Int, String).self) { group in
                var tags: [Int: String] = [:], number = 0
                // A few parts at a time fill the line better than one after the other.
                while number < Self.atOnce, try addPart() {}
                while let (done, tag) = try await group.next() {
                    tags[done] = tag
                    _ = try addPart()
                }
                return tags.sorted { $0.key < $1.key }.map(\.value)

                func addPart() throws -> Bool {
                    guard let part = try handle.read(upToCount: Self.partSize), !part.isEmpty else { return false }
                    number += 1
                    group.addTask { [number] in
                        let done = try await send("PUT", key, query: ["partNumber": "\(number)", "uploadId": upload], body: part)
                        sent(part.count)
                        return (number, done.tag)
                    }
                    return true
                }
            }
            let end = try await send("POST", key, query: ["uploadId": upload], body: Engine.bytes("complete", ["tags": tags]))
            // S3 can report a failed merge with status 200.
            if let _: String = try Engine.ask("tag", ["name": "Code"], end.body) { throw try Self.trouble(200, end.body) }
        } catch {
            // Unfinished uploads are invisible but cost money: clear them even when the task was cancelled.
            _ = await Task { try? await send("DELETE", key, query: ["uploadId": upload]) }.value
            throw error
        }
    }

    func delete(_ key: String) async throws { _ = try await send("DELETE", key) }

    /// The files whose name starts with `prefix`, and their sizes.
    func list(_ prefix: String) async throws -> [String: Int] {
        struct Page: Decodable { var files: [String: Int], next: String? }
        var found: [String: Int] = [:], next: String?
        repeat {
            var query = ["list-type": "2", "prefix": prefix]
            query["continuation-token"] = next
            let page: Page = try Engine.ask("listing", [:], await send("GET", "", query: query).body)
            found.merge(page.files) { $1 }
            next = page.next
        } while next != nil
        return found
    }

    public func link(_ key: String) -> URL { (try? Engine.ask("storageLink", ["storage": self, "key": key])) ?? publicBase }

    /// Uploads a small file, reads part of it back the way a viewer would, and deletes it.
    public func check() async throws {
        struct Check: Decodable { var put: Step, link: URL, range: String, delete: Step }
        let check: Check = try Engine.ask("check", ["storage": self])
        try await run([check.put])
        var request = URLRequest(url: check.link, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        request.setValue(check.range, forHTTPHeaderField: "range")
        let seen: Result<(Data, URLResponse), any Error>
        do { seen = .success(try await URLSession.shared.data(for: request)) } catch { seen = .failure(error) }
        try await run([check.delete])
        let (data, response) = try seen.get()
        let _: Nothing = try Engine.ask("checkAnswer", ["status": (response as? HTTPURLResponse)?.statusCode ?? 0], data)
    }

    /// What the storage means when it says no.
    public static func trouble(_ status: Int, _ answer: Data) throws -> EngineError {
        EngineError(code: "storage", message: try Engine.ask("storageTrouble", ["status": status], answer))
    }

    private func send(_ method: String, _ key: String, query: [String: String] = [:], headers: [String: String] = [:], body: Data = Data()) async throws -> (body: Data, tag: String) {
        struct Signed: Decodable { var url: URL, headers: [String: String] }
        var tries = 0
        while true {
            tries += 1
            let signed: Signed = try Engine.ask(
                "sign", ["storage": self, "method": method, "key": key, "query": query, "headers": headers, "now": Int(Date().timeIntervalSince1970)], body)
            var request = URLRequest(url: signed.url)
            request.httpMethod = method
            request.httpBody = body.isEmpty ? nil : body
            for (name, value) in signed.headers { request.setValue(value, forHTTPHeaderField: name) }
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let http = response as! HTTPURLResponse
                if (200..<300).contains(http.statusCode) { return (data, http.value(forHTTPHeaderField: "ETag") ?? "") }
                guard http.statusCode >= 500 || http.statusCode == 429, tries < 5 else { throw try Self.trouble(http.statusCode, data) }
            } catch let error as URLError {
                guard error.code != .cancelled, tries < 5 else { throw error }
            }
            try await Task.sleep(for: .seconds(pow(2, Double(tries - 1))))
        }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var sent = 0
    let total: Int
    let report: @Sendable (Double) -> Void
    init(total: Int, report: @escaping @Sendable (Double) -> Void) { (self.total, self.report) = (total, report) }
    @Sendable func add(_ n: Int) {
        let now = lock.withLock { sent += n; return sent }
        report(Double(now) / Double(max(total, 1)))
    }
}
