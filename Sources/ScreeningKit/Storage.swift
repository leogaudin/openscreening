import CryptoKit
import Foundation

/// Any storage that speaks the S3 protocol: Cloudflare R2, Amazon S3, Backblaze B2, Garage, MinIO and others.
public struct Storage: Sendable {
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

    public struct Failure: LocalizedError, Equatable {
        public var status: Int
        public var code: String
        /// What the storage says about it.
        public var detail = ""
        public var errorDescription: String? {
            switch code {
            case "InvalidAccessKeyId", "SignatureDoesNotMatch": "The storage did not accept the access key."
            case "NoSuchBucket": "The bucket does not exist."
            case "AccessDenied": "The access key may not write to this bucket."
            default: "The storage answered with an error (\(status)\(code.isEmpty ? "" : ", " + code)). \(detail)"
            }
        }
    }

    static let partSize = 16 * 1024 * 1024
    static let atOnce = 4
    static let everyoneMayKeep = "public, max-age=31536000, immutable"

    // MARK: Requests

    public func put(_ data: Data, key: String, type: String, cache: String, gzip: Bool = false) async throws {
        var headers = ["content-type": type, "cache-control": cache]
        if gzip { headers["content-encoding"] = "gzip" }
        _ = try await send("PUT", key, headers: headers, body: data)
    }

    /// Uploads a file in parts, so a dropped connection costs one part and not the whole film.
    public func put(file: URL, key: String, type: String, sent: @escaping @Sendable (Int) -> Void) async throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let size = Int(try handle.seekToEnd())
        try handle.seek(toOffset: 0)
        if size <= Self.partSize {
            try await put(try handle.readToEnd() ?? Data(), key: key, type: type, cache: Self.everyoneMayKeep)
            sent(size)
            return
        }
        let (answer, _) = try await send("POST", key, query: ["uploads": ""], headers: ["content-type": type, "cache-control": Self.everyoneMayKeep])
        guard let upload = Self.tag("UploadId", in: answer) else { throw Failure(status: 200, code: "NoUploadId") }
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
                        let (_, response) = try await send("PUT", key, query: ["partNumber": "\(number)", "uploadId": upload], body: part)
                        sent(part.count)
                        return (number, response.value(forHTTPHeaderField: "ETag") ?? "")
                    }
                    return true
                }
            }
            let list = tags.enumerated().map { "<Part><PartNumber>\($0 + 1)</PartNumber><ETag>\($1)</ETag></Part>" }.joined()
            let (end, _) = try await send("POST", key, query: ["uploadId": upload], body: Data("<CompleteMultipartUpload>\(list)</CompleteMultipartUpload>".utf8))
            // S3 can report a failed merge with status 200.
            if let code = Self.tag("Code", in: end) { throw Failure(status: 200, code: code) }
        } catch {
            // Unfinished uploads are invisible but cost money: clear them even when the task was cancelled.
            _ = await Task { try? await send("DELETE", key, query: ["uploadId": upload]) }.value
            throw error
        }
    }

    public func delete(_ key: String) async throws {
        _ = try await send("DELETE", key)
    }

    /// The files whose name starts with `prefix`, and their sizes.
    public func list(_ prefix: String) async throws -> [String: Int] {
        var found: [String: Int] = [:], next: String?
        repeat {
            var query = ["list-type": "2", "prefix": prefix]
            query["continuation-token"] = next
            let (data, _) = try await send("GET", "", query: query)
            for item in String(decoding: data, as: UTF8.self).matches(of: /(?s)<Contents>(.*?)<\/Contents>/) {
                let entry = Data(item.1.utf8)
                if let key = Self.tag("Key", in: entry) { found[Self.plain(key)] = Self.tag("Size", in: entry).flatMap(Int.init) ?? 0 }
            }
            next = Self.tag("NextContinuationToken", in: data).map(Self.plain)
        } while next != nil
        return found
    }

    public func link(_ key: String) -> URL { publicBase.appending(path: key) }

    // MARK: Signature version 4

    private func send(_ method: String, _ key: String, query: [String: String] = [:], headers: [String: String] = [:], body: Data = Data()) async throws -> (Data, HTTPURLResponse) {
        var tries = 0
        while true {
            tries += 1
            let request = sign(method, key, query: query, headers: headers, body: body, date: Date())
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let http = response as! HTTPURLResponse
                if (200..<300).contains(http.statusCode) { return (data, http) }
                let failure = Failure(status: http.statusCode, code: Self.tag("Code", in: data) ?? "", detail: Self.tag("Message", in: data) ?? "")
                guard http.statusCode >= 500 || http.statusCode == 429, tries < 5 else { throw failure }
            } catch let error as URLError {
                guard error.code != .cancelled, tries < 5 else { throw error }
            }
            try await Task.sleep(for: .seconds(pow(2, Double(tries - 1))))
        }
    }

    func sign(_ method: String, _ key: String, query: [String: String], headers: [String: String], body: Data, date: Date) -> URLRequest {
        let path = "/" + Self.escape(bucket) + (key.isEmpty ? "" : "/" + key.split(separator: "/", omittingEmptySubsequences: false).map { Self.escape(String($0)) }.joined(separator: "/"))
        let base = endpoint.path().hasSuffix("/") ? String(endpoint.path().dropLast()) : endpoint.path()
        let queryText = query.map { "\(Self.escape($0))=\(Self.escape($1))" }.sorted().joined(separator: "&")
        var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        parts.percentEncodedPath = base + path
        parts.percentEncodedQuery = queryText.isEmpty ? nil : queryText

        let stamp = date.formatted(Date.ISO8601FormatStyle(timeZone: .gmt).year().month().day().dateSeparator(.omitted)
            .time(includingFractionalSeconds: false).timeSeparator(.omitted).timeZone(separator: .omitted))
        let day = String(stamp.prefix(8))
        let hash = Self.hex(SHA256.hash(data: body))
        var all = headers
        // The system adds a content type to any request with a body, and Amazon refuses one that isn't signed.
        if !body.isEmpty, all["content-type"] == nil { all["content-type"] = "application/octet-stream" }
        all["host"] = endpoint.host()! + (endpoint.port.map { ":\($0)" } ?? "")
        all["x-amz-date"] = stamp
        all["x-amz-content-sha256"] = hash
        all["x-amz-security-token"] = sessionToken
        let names = all.keys.sorted()
        let canonical = [method, base + path, queryText, names.map { "\($0):\(all[$0]!)\n" }.joined(), names.joined(separator: ";"), hash].joined(separator: "\n")
        let scope = "\(day)/\(region)/s3/aws4_request"
        let text = ["AWS4-HMAC-SHA256", stamp, scope, Self.hex(SHA256.hash(data: Data(canonical.utf8)))].joined(separator: "\n")
        let mac = { (key: Data, value: String) in Data(HMAC<SHA256>.authenticationCode(for: Data(value.utf8), using: SymmetricKey(data: key))) }
        let signing = mac(mac(mac(mac(Data("AWS4\(secretKey)".utf8), day), region), "s3"), "aws4_request")
        let signature = mac(signing, text).map { String(format: "%02x", $0) }.joined()

        var request = URLRequest(url: parts.url!)
        request.httpMethod = method
        request.httpBody = body.isEmpty ? nil : body
        for (name, value) in all where name != "host" { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("AWS4-HMAC-SHA256 Credential=\(accessKey)/\(scope), SignedHeaders=\(names.joined(separator: ";")), Signature=\(signature)", forHTTPHeaderField: "authorization")
        return request
    }

    static func hex(_ digest: some Sequence<UInt8>) -> String { digest.map { String(format: "%02x", $0) }.joined() }

    static func escape(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"))!
    }

    static func tag(_ name: String, in data: Data) -> String? {
        let text = String(decoding: data, as: UTF8.self)
        guard let a = text.range(of: "<\(name)>"), let b = text.range(of: "</\(name)>", range: a.upperBound..<text.endIndex) else { return nil }
        return String(text[a.upperBound..<b.lowerBound])
    }

    static func plain(_ s: String) -> String {
        s.replacing("&lt;", with: "<").replacing("&gt;", with: ">").replacing("&quot;", with: "\"").replacing("&#39;", with: "'").replacing("&amp;", with: "&")
    }
}

extension Storage {
    struct Missing: LocalizedError {
        var names: [String]
        var errorDescription: String? { "Set these first: \(names.joined(separator: ", "))" }
    }

    public init(environment e: [String: String]) throws {
        let needed = ["S3_ENDPOINT", "S3_BUCKET", "S3_ACCESS_KEY", "S3_SECRET_KEY", "PUBLIC_URL"]
        let missing = needed.filter { (e[$0] ?? "").isEmpty }
        guard missing.isEmpty, let endpoint = URL(string: e["S3_ENDPOINT"]!), let base = URL(string: e["PUBLIC_URL"]!) else {
            throw Missing(names: missing.isEmpty ? ["S3_ENDPOINT", "PUBLIC_URL"] : missing)
        }
        self.init(endpoint: endpoint, region: e["S3_REGION"] ?? "auto", bucket: e["S3_BUCKET"]!,
                  accessKey: e["S3_ACCESS_KEY"]!, secretKey: e["S3_SECRET_KEY"]!, sessionToken: e["S3_SESSION_TOKEN"], publicBase: base)
    }
}
