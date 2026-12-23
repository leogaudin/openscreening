import Foundation
import IOKit.ps
import ScreeningKit
import ServiceManagement
import StoreKit

/// Films that viewers get straight from this Mac.
extension Cinema {
    static var relayAddress: URL? {
        (UserDefaults.standard.string(forKey: "relay") ?? Bundle.main.object(forInfoDictionaryKey: "OpenScreeningRelay") as? String).flatMap(URL.init(string:))
    }

    /// The secret is this Mac's account at the relay: whoever has it has the credit.
    static func relaySecret(in secrets: any Secrets) throws -> String {
        if let kept = secrets.load("relay") { return String(decoding: kept, as: UTF8.self) }
        let new = Relay.newSecret()
        try secrets.save(Data(new.utf8), for: "relay")
        return new
    }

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
                while !Task.isCancelled {
                    if let new = try? await relay.account() { account = new }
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

    private func stopShowing() {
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

    func buy(_ product: Product) async throws {
        guard let relay else { return }
        let account = try await signIn(to: relay)
        if case .success(let bought) = try await product.purchase(options: [.appAccountToken(account.token)]) { try await redeem(bought) }
    }

    /// A purchase is only finished once the relay has added its credit, so none gets lost on the way.
    private func redeem(_ bought: VerificationResult<Transaction>) async throws {
        guard let relay, case .verified(let transaction) = bought else { return }
        if transaction.revocationDate == nil { account = try await relay.buy(bought.jwsRepresentation) }
        await transaction.finish()
    }

    /// Purchases that were interrupted, or approved later by a parent.
    func redeemOpenPurchases() async {
        guard relay != nil else { return }
        for await bought in Transaction.unfinished { try? await redeem(bought) }
        for await bought in Transaction.updates { try? await redeem(bought) }
    }
}
