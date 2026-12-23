import ScreeningKit
import StoreKit
import SwiftUI

/// What is left of the credit, and how to get more.
struct CreditSheet: View {
    @Bindable var cinema: Cinema
    @State private var product: Product?
    @State private var isLoading = true
    @State private var isBuying = false
    @State private var trouble: String?
    @State private var elsewhere: Cinema.BoughtElsewhere?

    /// Ten minutes in full 1080p.
    private static let viewing = 0.6e9
    private static let subscriptions = URL(string: "https://apps.apple.com/account/subscriptions")!

    /// The plan as this copy of the app sells it: Apple only allows its own shop in apps from the App Store, and only there.
    private struct Offer {
        var gb: Double, price: String, buy: () -> Void
    }

    private var account: RelayAccount? { cinema.account }

    private var offer: Offer? {
        guard let account = cinema.account else { return nil }
        if cinema.isFromAppStore {
            guard let product, let gb = account.apple?.products[product.id] else { return nil }
            return Offer(gb: gb, price: product.displayPrice) { attempt { try await cinema.buy(product) } }
        }
        guard let plan = account.plan, let shop = account.shop else { return nil }
        return Offer(gb: plan.gb, price: plan.costs) { cinema.pay(at: shop) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 5) {
                Text(cinema.account?.left.map { $0 > 0 ? $0.credit + " left" : "No credit left" } ?? "Credit").font(.system(size: 28, weight: .bold)).tracking(-0.6).contentTransition(.numericText())
                if let why = cinema.account?.blocked {
                    Text("The relay doesn't show films from this Mac any more: \(why)").foregroundStyle(Palette.bad).fixedSize(horizontal: false, vertical: true)
                } else if let left = cinema.account?.left {
                    Text(left > 0 ? "Enough for about \(max(1, Int(Double(left) / Self.viewing))) viewings of a 10-minute film." : "Viewers can't open your films right now.")
                        .foregroundStyle(left > 0 ? Palette.quiet : Palette.bad)
                }
            }
            Text("Films on this Mac reach your viewers through our relay. It passes them on and keeps nothing. It can't open private films. What it sends to viewers uses up your credit.\(allowance)")
                .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            if let account = cinema.account { shop(account) }
            if offer != nil, account?.terms != nil || account?.privacy != nil {
                HStack(spacing: 6) {
                    Text("The plan renews every month until you cancel.").foregroundStyle(Palette.quiet)
                    if let terms = account?.terms { Link("Terms", destination: terms).buttonStyle(.plain).fontWeight(.semibold).foregroundStyle(Palette.bulbText) }
                    if let privacy = account?.privacy { Link("Privacy", destination: privacy).buttonStyle(.plain).fontWeight(.semibold).foregroundStyle(Palette.bulbText) }
                }
                .font(.system(size: 12)).padding(.top, -8)
            }
            if cinema.payment != nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Your credit appears here once you have paid in the browser.").font(.system(size: 13)).foregroundStyle(Palette.quiet)
                }
            }
            if let trouble { Text(trouble).font(.system(size: 13)).foregroundStyle(Palette.bad).fixedSize(horizontal: false, vertical: true) }
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("No credit needed:").foregroundStyle(Palette.quiet)
                        link("Connect storage") { cinema.sheet = .storage }
                        Text("or").foregroundStyle(Palette.quiet)
                        link("Use your own relay") { cinema.sheet = .relay }
                    }
                    if cinema.isFromAppStore, cinema.account?.apple != nil {
                        HStack {
                            Text("Bought before?").foregroundStyle(Palette.quiet)
                            link("Restore purchases") { attempt { try await cinema.restorePurchases() } }.disabled(isBuying)
                        }
                    }
                    HStack {
                        Text("More than one Mac?").foregroundStyle(Palette.quiet)
                        link("Share this account") { cinema.sheet = .account }
                    }
                }
                .font(.system(size: 12))
                Spacer()
                Button("Done") { cinema.sheet = nil }.buttonStyle(Secondary()).keyboardShortcut(.cancelAction)
            }
        }
        .padding(28).frame(width: 480).background(Palette.wall).foregroundStyle(Palette.ink)
        .alert("Your plan is on another Mac", isPresented: Binding { elsewhere != nil } set: { if !$0 { elsewhere = nil } }, presenting: elsewhere) { bought in
            Button("Move it here") { attempt { try await cinema.takeOver(bought) } }
            Button("Use it on both") { cinema.sheet = .account }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("If you still have that Mac, both can use the plan: copy the key there. If you move the plan, that Mac keeps only its free credit.")
        }
        .animation(.smooth, value: cinema.account).animation(.smooth, value: cinema.payment != nil)
        .task {
            guard let relay = cinema.relay else { return }
            do {
                let account = try await relay.account()
                cinema.account = account
                if cinema.isFromAppStore { product = try await Product.products(for: Array((account.apple?.products ?? [:]).keys)).first { $0.type == .autoRenewable } }
            } catch { trouble = error.localizedDescription }
            isLoading = false
        }
    }

    @ViewBuilder private func shop(_ account: RelayAccount) -> some View {
        if account.seller != nil || offer != nil {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(offer.map { "\($0.gb.formatted()) GB every month" } ?? "Monthly plan").font(.system(size: 15, weight: .semibold))
                    Text(note(account)).font(.system(size: 13)).foregroundStyle(Palette.quiet)
                }
                Spacer()
                if let page = manage(account) { Link("Manage", destination: page).buttonStyle(Secondary()) }
                // The App Store sells the same plan only once. On the web, a second one helps when this month is used up.
                if let offer, account.seller == nil || (!cinema.isFromAppStore && !account.canShow) {
                    Button(action: offer.buy) { Label(account.seller == nil ? "Subscribe" : "Add another", systemImage: cinema.isFromAppStore ? "" : "arrow.up.right").labelStyle(Arrow(isShown: !cinema.isFromAppStore)) }
                        .buttonStyle(Primary()).disabled(isBuying)
                }
            }
            .padding([.vertical, .trailing], 12).padding(.leading, 16).background(Palette.panel, in: .rect(cornerRadius: 14)).overlay(RoundedRectangle(cornerRadius: 14).stroke(Palette.hairline))
        } else if !cinema.isFromAppStore, let page = account.shop {
            Button { cinema.pay(at: page) } label: { Label("Get more credit", systemImage: "arrow.up.right") }.buttonStyle(Primary())
        } else if cinema.isFromAppStore, isLoading {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(10)
        } else if cinema.isFromAppStore, account.apple != nil {
            Text("Credit can't be bought right now.").font(.system(size: 13)).foregroundStyle(Palette.quiet)
        }
    }

    private func note(_ account: RelayAccount) -> String {
        switch (account.seller, cinema.isFromAppStore) {
        case (nil, _): "\(offer?.price ?? "") a month. Cancel any time."
        case ("apple", false): "You have this plan from the App Store."
        case ("stripe", true): "You have this plan from our website."
        default: "You have this plan."
        }
    }

    /// Whoever sold the plan also changes the card and cancels it.
    private func manage(_ account: RelayAccount) -> URL? {
        switch account.seller {
        case "apple": Self.subscriptions
        case "stripe" where !cinema.isFromAppStore: account.plan?.manage
        default: nil
        }
    }

    private func link(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(.plain).fontWeight(.semibold).foregroundStyle(Palette.bulbText)
    }

    private var allowance: String { cinema.account?.free.map { $0 > 0 ? " You get \($0.formatted()) GB for free every 30 days." : "" } ?? "" }

    private func attempt(_ work: @escaping () async throws -> Void) {
        isBuying = true
        trouble = nil
        Task {
            do { try await work() } catch let bought as Cinema.BoughtElsewhere { elsewhere = bought } catch { trouble = error.localizedDescription }
            isBuying = false
        }
    }
}

/// Only a button that opens the browser has an arrow.
private struct Arrow: LabelStyle {
    var isShown: Bool

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            if isShown { configuration.icon }
            configuration.title
        }
    }
}

extension Int {
    /// Credit is shown in GB with one decimal: 4.9 GB.
    var credit: String { (Double(Swift.max(0, self)) / 1e9).formatted(.number.precision(.fractionLength(self < 100_000_000_000 ? 1 : 0))) + " GB" }
}
