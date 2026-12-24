import Foundation
import IOKit.ps
import ScreeningKit
import ServiceManagement
import StoreKit

/// Films that viewers get straight from this Mac.
extension Cinema {
    /// The secret is this Mac's account at a relay: whoever has it has the credit. Every relay gets one of its own.
    static func relay(at address: URL, key: String?, in secrets: any Secrets) throws -> Relay {
        let name = account(at: address)
        if let kept = secrets.load(name) { return Relay(address: address, secret: String(decoding: kept, as: UTF8.self), key: key) }
        let new = try Relay.newSecret()
        try secrets.save(Data(new.utf8), for: name)
        return Relay(address: address, secret: new, key: key)
    }

    /// Where the secret for a relay is kept.
    static func account(at address: URL) -> String { "relay " + (address.host() ?? "") }

    static func ownRelayKey(in secrets: any Secrets) -> String? { secrets.load("relay key").map { String(decoding: $0, as: UTF8.self) } }
    var ownRelayKey: String? { Self.ownRelayKey(in: secrets) }

    var shown: [Film] { films.filter { $0.place == .mac } }

    func signIn(to relay: Relay) async throws -> RelayAccount {
        if let account { return account }
        let new = try await relay.account()
        account = new
        return new
    }

    /// Answers viewers as long as a film is shown from this Mac.
    func keepShowing() {
        guard let relay, !shown.isEmpty else { return stopShowing() }
        guard showing.isEmpty else { return }
        let find = library.find
        showing = [
            Task {
                await relay.run(
                    find: find,
                    sent: { slug, _ in Task { @MainActor in self.watched[slug] = .now } },
                    state: { state in Task { @MainActor in self.relayState = state } })
            },
            Task {
                var awake: (any NSObjectProtocol)?
                defer { awake.map(ProcessInfo.processInfo.endActivity) }
                var seen = Date.distantPast
                while !Task.isCancelled {
                    // A quiet relay can sleep: it is only asked again after somebody has watched.
                    let latest = watched.values.max() ?? .distantPast
                    if account == nil || latest > seen, let new = try? await relay.account() { (account, seen) = (new, latest) }
                    // A battery should not run empty for a film that nobody watches.
                    if isPluggedIn, awake == nil {
                        awake = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "Showing films to viewers")
                    } else if !isPluggedIn, let on = awake {
                        ProcessInfo.processInfo.endActivity(on)
                        awake = nil
                    }
                    try? await Task.sleep(for: .seconds(60))
                }
            },
        ]
    }

    func stopShowing() {
        showing.forEach { $0.cancel() }
        showing = []
    }

    /// The old connection died while the Mac was asleep.
    func wake() {
        stopShowing()
        keepShowing()
    }

    func isWatched(_ film: Film, at time: Date) -> Bool { watched[film.slug].map { time.timeIntervalSince($0) < 25 } ?? false }

    private var isPluggedIn: Bool {
        let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        return IOPSGetProvidingPowerSourceType(info).takeUnretainedValue() as String == kIOPMACPowerKey
    }

    var opensAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do { try newValue ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() } catch { message = error.localizedDescription }
        }
    }

    // MARK: Credit

    func pay(at shop: URL) {
        NSWorkspace.shared.open(shop)
        waitForPayment()
    }

    /// Looks for new credit every few seconds, for half an hour at most.
    func waitForPayment() {
        guard let relay, let before = account else { return }
        payment?.cancel()
        payment = Task {
            for _ in 0..<600 {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard let new = try? await relay.account(), !Task.isCancelled else { continue }
                account = new
                if new.left ?? 0 > before.left ?? 0 { break }
            }
            payment = nil
        }
    }

    func buy(_ product: Product) async throws {
        guard let relay, let apple = try await signIn(to: relay).apple else { return }
        if case .success(let bought) = try await product.purchase(options: [.appAccountToken(apple.token)]) { try await redeem(bought) }
    }

    /// A purchase is only finished once the relay has added its credit, so none gets lost on the way.
    private func redeem(_ bought: VerificationResult<Transaction>) async throws {
        guard ownRelay == nil, let relay, case .verified(let transaction) = bought else { return }
        var paid: RelayAccount?
        if transaction.revocationDate == nil { paid = try await relay.buy(bought.jwsRepresentation) }
        await transaction.finish()
        guard let paid else { return }
        guard try await signIn(to: relay).name == paid.name else { throw BoughtElsewhere(transaction: bought.jwsRepresentation) }
        account = paid
    }

    /// The same Apple Account bought it on another Mac, for the account there.
    struct BoughtElsewhere: Error { var transaction: String }

    func takeOver(_ bought: BoughtElsewhere) async throws { account = try await relay?.takeOver(bought.transaction) }

    struct NothingBought: LocalizedError {
        var errorDescription: String? { "This Apple Account has no plan to restore." }
    }

    func restorePurchases() async throws {
        guard let relay, let apple = try await signIn(to: relay).apple else { return }
        try await AppStore.sync()
        var isFound = false
        for product in apple.products.keys {
            // `currentEntitlements` misses a purchase for the first seconds.
            guard let latest = await Transaction.latest(for: product), case .verified(let bought) = latest, bought.revocationDate == nil, bought.expirationDate ?? .distantFuture > .now else { continue }
            isFound = true
            try await redeem(latest)
        }
        if !isFound { throw NothingBought() }
    }

    /// Purchases that were interrupted, or approved later by a parent.
    func redeemOpenPurchases() async {
        guard isFromAppStore else { return }
        for await bought in Transaction.unfinished { try? await redeem(bought) }
        for await bought in Transaction.updates { try? await redeem(bought) }
    }
}
