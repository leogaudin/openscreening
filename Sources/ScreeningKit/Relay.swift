import Foundation
import os

/// What this Mac has at a relay.
public struct RelayAccount: Codable, Sendable, Equatable {
    public struct Apple: Codable, Sendable, Equatable {
        /// Ties a purchase to this account.
        public var token: UUID
        /// GB by App Store product.
        public var products: [String: Double]
    }

    /// Credit for every month, paid on a page in the browser.
    public struct Plan: Codable, Sendable, Equatable {
        public var gb: Double
        /// The price as people read it, for example €4.99.
        public var costs: String
        /// Where to change the card or cancel.
        public var manage: URL
    }

    /// Part of every link to a film on this Mac.
    public var name: String
    public var blocked: String?
    /// Bytes that can still be sent to viewers. Nil when the relay doesn't count.
    public var left: Int?
    /// GB that the relay gives everybody each 30 days.
    public var free: Double?
    /// Where to get more credit, if this relay has a shop. With a plan, this page sells it.
    public var shop: URL?
    public var plan: Plan?
    /// What people agree to when they buy, and what happens to their data. Whoever runs the relay writes these pages.
    public var terms: URL?, privacy: URL?
    /// Who sold the plan that this account has now: "stripe", "apple", or another shop of the relay.
    public var seller: String?
    /// Nil when this relay sells nothing in the App Store.
    public var apple: Apple?

    public var canShow: Bool { left != 0 && blocked == nil }
}

/// Shows films straight from this Mac. The Mac only makes outgoing connections: one stays open, and on it the relay asks for
/// what a viewer needs. Each answer is a request of its own. See relay/src/relay.js.
public final class Relay: Sendable {
    public enum State: Sendable, Equatable { case connecting, online, offline(String) }

    public struct Failure: LocalizedError, Equatable {
        public var status: Int
        public var code: String
        public var errorDescription: String? { try? Engine.ask("relayTrouble", ["status": status, "code": code]) }
    }

    /// How many answers are sent at the same time.
    static let atOnce = 6
    /// How often this Mac checks its line, and how long it waits for a sign of life.
    static let patience = Duration.seconds(20)

    public let address: URL
    private let secret: String, key: String?, mac: String
    private let session: URLSession

    /// `secret` is the account, `key` opens a relay that isn't for everybody, and `mac` tells several Macs with one account apart.
    public init(address: URL, secret: String, key: String? = nil, mac: String = UUID().uuidString) {
        (self.address, self.secret, self.key, self.mac) = (address, secret, key, mac)
        let settings = URLSessionConfiguration.ephemeral
        settings.httpMaximumConnectionsPerHost = Self.atOnce + 2
        settings.urlCache = nil
        session = URLSession(configuration: settings)
    }

    deinit { session.invalidateAndCancel() }

    public static func newSecret() throws -> String { try Engine.ask("newSecret") }
    public static func isSecret(_ text: String) -> Bool { (try? Engine.ask("isSecret", ["text": text])) ?? false }

    /// What comes before the name of a film in its link.
    public func base(of account: RelayAccount) -> URL { address.appending(path: account.name) }
    public func page(_ slug: String, of account: RelayAccount) -> URL { base(of: account).appending(path: slug) }

    // MARK: Account

    public func account() async throws -> RelayAccount { try await ask("GET", "v1/account") }

    /// Leaves nothing of the account at the relay, for all Macs that use it.
    public func deleteAccount() async throws {
        let (_, response) = try await session.data(for: request("DELETE", "v1/account")), status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 204 else { throw Failure(status: status, code: "") }
    }

    /// Adds credit for a purchase that Apple signed. Sending it twice is safe.
    public func buy(_ transaction: String) async throws -> RelayAccount {
        try await ask("POST", "v1/shops/apple", body: JSONEncoder().encode(["transaction": transaction]))
    }

    /// Moves a purchase, with what is left of it, from the account that has it to this one.
    public func takeOver(_ transaction: String) async throws -> RelayAccount {
        try await ask("POST", "v1/account/purchase", body: JSONEncoder().encode(["transaction": transaction]))
    }

    private func ask(_ method: String, _ path: String, body: Data? = nil) async throws -> RelayAccount {
        var request = request(method, path)
        request.httpBody = body
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, let account = try? JSONDecoder().decode(RelayAccount.self, from: data) else {
            throw Failure(status: status, code: (try? JSONDecoder().decode([String: String].self, from: data))?["error"] ?? "")
        }
        return account
    }

    private func request(_ method: String, _ path: String) -> URLRequest {
        var request = URLRequest(url: address.appending(path: path))
        request.httpMethod = method
        request.setValue("Bearer " + secret, forHTTPHeaderField: "authorization")
        if let key { request.setValue(key, forHTTPHeaderField: "x-access-key") }
        return request
    }

    // MARK: Showing films

    /// What a viewer needs, and which bytes of the file that is.
    struct Question: Codable { var id: String, film: String, file: String, range: String? }
    struct Part: Decodable { var start: Int, end: Int, range: String? }

    /// Answers viewers until the task is cancelled. `find` gives a file of a film, `sent` hears how much of it was sent.
    public func run(find: @escaping @Sendable (_ file: String, _ film: String) -> Shelved?, sent: @escaping @Sendable (_ film: String, _ bytes: Int) -> Void = { _, _ in },
                    state: @escaping @Sendable (State) -> Void = { _ in }) async {
        var pause = 1.0
        while !Task.isCancelled {
            var request = request("GET", "v1/line")
            request.url?.append(queryItems: [URLQueryItem(name: "mac", value: mac)])
            let line = session.webSocketTask(with: request)
            defer { line.cancel(with: .goingAway, reason: nil) }
            do {
                state(.connecting)
                line.resume()
                try await line.ping(within: Self.patience)
                state(.online)
                pause = 1
                try await withThrowingDiscardingTaskGroup { group in
                    // Without an answer to a ping the line is dead: closing it also ends the wait for the next question.
                    group.addTask {
                        do {
                            while true {
                                try await Task.sleep(for: Self.patience)
                                try await line.ping(within: Self.patience)
                            }
                        } catch { line.cancel(with: .goingAway, reason: nil) }
                    }
                    let desk = Desk(places: Self.atOnce)
                    while true {
                        guard case .string(let text) = try await line.receive(), let question = try? JSONDecoder().decode(Question.self, from: Data(text.utf8)) else { continue }
                        await desk.enter()
                        group.addTask {
                            await self.answer(question, find: find, sent: sent)
                            await desk.leave()
                        }
                    }
                }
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
        guard let file = find(question.file, question.film), let part: Part = try? Engine.ask("answer", ["question": question, "size": file.size]),
              let data = try? file.read(part.start..<part.end) else {
            _ = try? await session.data(for: request("DELETE", path))
            return
        }
        var request = request("PUT", path)
        request.setValue("application/octet-stream", forHTTPHeaderField: "content-type")
        if let range = part.range { request.setValue(range, forHTTPHeaderField: "content-range") }
        // Viewers often leave or jump before a piece has arrived: then the relay hangs up, and that is fine.
        guard let response = try? await upload(data, request), (response as? HTTPURLResponse)?.statusCode == 204 else { return }
        sent(question.film, data.count)
    }

    /// After a quiet time the relay may have closed connections that this Mac still counts on. Trying again opens new ones.
    private func upload(_ data: Data, _ request: URLRequest) async throws -> URLResponse {
        for _ in 0...Self.atOnce {
            do { return try await session.upload(for: request, from: data).1 } catch URLError.networkConnectionLost {}
        }
        throw URLError(.networkConnectionLost)
    }
}

/// Lets a few answers go out at the same time. The others wait.
private actor Desk {
    private var free: Int
    private var queue: [CheckedContinuation<Void, Never>] = []
    init(places: Int) { free = places }

    func enter() async {
        if free > 0 { free -= 1 } else { await withCheckedContinuation { queue.append($0) } }
    }

    func leave() {
        if queue.isEmpty { free += 1 } else { queue.removeFirst().resume() }
    }
}

extension URLSessionWebSocketTask {
    /// Fails when the other side doesn't answer in time. Cancelling the connection answers the ping with an error.
    func ping(within limit: Duration) async throws {
        let alarm = Task {
            try await Task.sleep(for: limit)
            cancel(with: .goingAway, reason: nil)
        }
        defer { alarm.cancel() }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            // Apple calls back twice when the line breaks while it is being closed. Only the first time counts.
            let waiting = OSAllocatedUnfairLock<CheckedContinuation<Void, any Error>?>(initialState: done)
            sendPing { error in waiting.withLock { $0.take() }?.resume(with: error.map(Result.failure) ?? .success(())) }
        }
    }
}
