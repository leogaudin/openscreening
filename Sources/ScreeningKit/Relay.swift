import Foundation

/// What this Mac has at the relay.
public struct RelayAccount: Codable, Sendable, Equatable {
    /// Part of every link to a film on this Mac.
    public var name: String
    /// Ties a purchase to this account.
    public var token: UUID
    /// Bytes that can still be sent to viewers.
    public var balance: Int
    public var blocked: String?
    /// Credits by App Store product.
    public var products: [String: Int]
}

/// Shows films straight from this Mac. The Mac only makes outgoing requests: one stays open, and the relay writes on it what
/// a viewer needs. Each answer is a request of its own. See relay/relay.mjs.
public final class Relay: Sendable {
    public enum State: Sendable, Equatable { case connecting, online, offline(String) }

    public struct Failure: LocalizedError, Equatable {
        public var status: Int
        public var code: String
        public var errorDescription: String? {
            switch code {
            case "accounts": "Too many Macs joined from this network today. Try again tomorrow."
            case "signature", "app", "product", "account": "The relay did not accept this purchase."
            case "refunded": "This purchase was refunded."
            default: "The relay answered with an error (\(status)\(code.isEmpty ? "" : ", " + code))."
            }
        }
    }

    /// The most that one answer carries, and how many are sent at the same time.
    static let most = 32 << 20, atOnce = 6

    public let address: URL
    private let secret: String
    private let session: URLSession

    public init(address: URL, secret: String) {
        (self.address, self.secret) = (address, secret)
        let settings = URLSessionConfiguration.ephemeral
        settings.httpMaximumConnectionsPerHost = Self.atOnce + 2
        settings.urlCache = nil
        session = URLSession(configuration: settings)
    }

    deinit { session.invalidateAndCancel() }

    public static func newSecret() -> String { Vault.random(32).base64URL }

    public func page(_ slug: String, of account: RelayAccount) -> URL { address.appending(path: account.name).appending(path: slug) }

    // MARK: Account

    public func account() async throws -> RelayAccount { try await ask("GET", "v1/account") }

    /// Adds credit for a purchase that Apple signed. Sending it twice is safe.
    public func buy(_ transaction: String) async throws -> RelayAccount {
        try await ask("POST", "v1/credit", body: JSONEncoder().encode(["transaction": transaction]))
    }

    private func ask(_ method: String, _ path: String, body: Data? = nil) async throws -> RelayAccount {
        var request = request(method, path)
        request.httpBody = body
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Failure(status: status, code: (try? JSONDecoder().decode([String: String].self, from: data))?["error"] ?? "") }
        return try JSONDecoder().decode(RelayAccount.self, from: data)
    }

    private func request(_ method: String, _ path: String) -> URLRequest {
        var request = URLRequest(url: address.appending(path: path))
        request.httpMethod = method
        request.setValue("Bearer " + secret, forHTTPHeaderField: "authorization")
        return request
    }

    // MARK: Showing films

    struct Question: Codable { var id: String, film: String, file: String, range: String? }

    /// Answers viewers until the task is cancelled. `find` gives a file of a film, `sent` hears how much of it was sent.
    public func run(find: @escaping @Sendable (_ file: String, _ film: String) -> Shelved?, sent: @escaping @Sendable (_ film: String, _ bytes: Int) -> Void = { _, _ in },
                    state: @escaping @Sendable (State) -> Void = { _ in }) async {
        var pause = 1.0
        while !Task.isCancelled {
            do {
                state(.connecting)
                var request = request("GET", "v1/line")
                // The relay writes an empty line every 15 seconds. Silence means that the line is dead.
                request.timeoutInterval = 40
                let (bytes, response) = try await session.bytes(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200 else { throw Failure(status: status, code: "") }
                state(.online)
                pause = 1
                try await withThrowingTaskGroup(of: Void.self) { group in
                    var open = 0
                    for try await line in bytes.lines {
                        guard let question = try? JSONDecoder().decode(Question.self, from: Data(line.utf8)) else { continue }
                        if open == Self.atOnce { try await group.next(); open -= 1 }
                        open += 1
                        group.addTask { await self.answer(question, find: find, sent: sent) }
                    }
                }
                throw URLError(.networkConnectionLost)
            } catch {
                guard !Task.isCancelled else { return }
                state(.offline(error.localizedDescription))
                try? await Task.sleep(for: .seconds(pause))
                pause = min(pause * 2, 30)
            }
        }
    }

    private func answer(_ question: Question, find: (String, String) -> Shelved?, sent: (String, Int) -> Void) async {
        let path = "v1/answer/" + question.id
        guard let file = find(question.file, question.film), let range = Self.range(question.range, of: file.size), let data = try? file.read(range) else {
            _ = try? await session.data(for: request("DELETE", path))
            return
        }
        var request = request("PUT", path)
        request.setValue("application/octet-stream", forHTTPHeaderField: "content-type")
        if question.range != nil { request.setValue("bytes \(range.lowerBound)-\(range.upperBound - 1)/\(file.size)", forHTTPHeaderField: "content-range") }
        // Viewers often leave or jump before a piece has arrived: then the relay hangs up, and that is fine.
        guard let (_, response) = try? await session.upload(for: request, from: data), (response as? HTTPURLResponse)?.statusCode == 204 else { return }
        sent(question.film, data.count)
    }

    /// The bytes to send: `bytes=0-99`, or `bytes=100-` for the rest. Whole files only when they are small.
    static func range(_ text: String?, of size: Int) -> Range<Int>? {
        guard let text else { return size <= most ? 0..<size : nil }
        guard let match = text.wholeMatch(of: /bytes=(\d+)-(\d*)/), let first = Int(match.1), first < size else { return nil }
        let end = min(Int(match.2).map { $0 + 1 } ?? size, size, first + most)
        return first < end ? first..<end : nil
    }
}
