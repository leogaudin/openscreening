import ScreeningKit
import StoreKit
import SwiftUI

/// What is left of the credit, and how to get more.
struct CreditSheet: View {
    @Bindable var cinema: Cinema
    @State private var products: [Product]?
    @State private var isBuying = false
    @State private var trouble: String?

    /// Ten minutes in full 1080p.
    private static let viewing = 0.6e9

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
            if cinema.account?.apple != nil, products?.isEmpty != true || cinema.account?.shop == nil {
                VStack(spacing: 8) {
                    if let products, !products.isEmpty {
                        ForEach(products) { product in
                            HStack {
                                Text(product.displayName).font(.system(size: 15, weight: .semibold))
                                Spacer()
                                Button(product.displayPrice) { buy(product) }.buttonStyle(Primary()).disabled(isBuying)
                            }
                            .padding(.leading, 16).padding(8).background(Palette.panel, in: .rect(cornerRadius: 14)).overlay(RoundedRectangle(cornerRadius: 14).stroke(Palette.hairline))
                        }
                    } else if products == nil {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(10)
                    } else {
                        Text("Credit can't be bought right now.").font(.system(size: 13)).foregroundStyle(Palette.quiet)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            if let account = cinema.account, let shop = account.shop {
                if let plan = account.plan { offer(plan, of: account, at: shop) } else {
                    Button { cinema.pay(at: shop) } label: { Label("Get more credit", systemImage: "arrow.up.right") }.buttonStyle(Primary())
                }
                if cinema.payment != nil {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Your credit appears here once you have paid in the browser.").font(.system(size: 13)).foregroundStyle(Palette.quiet)
                    }
                }
            }
            if let trouble { Text(trouble).font(.system(size: 13)).foregroundStyle(Palette.bad).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Text("No credit needed:").font(.system(size: 12)).foregroundStyle(Palette.quiet)
                Button("Connect storage") { cinema.sheet = .storage }.buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.bulbText)
                Text("or").font(.system(size: 12)).foregroundStyle(Palette.quiet)
                Button("Use your own relay") { cinema.sheet = .relay }.buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.bulbText)
                Spacer()
                Button("Done") { cinema.sheet = nil }.buttonStyle(Secondary()).keyboardShortcut(.cancelAction)
            }
        }
        .padding(28).frame(width: 480).background(Palette.wall).foregroundStyle(Palette.ink)
        .animation(.smooth, value: cinema.account?.left).animation(.smooth, value: cinema.payment != nil)
        .task {
            guard let relay = cinema.relay else { return }
            do {
                let account = try await relay.account()
                cinema.account = account
                products = try await Product.products(for: Array((account.apple?.products ?? [:]).keys)).sorted { $0.price < $1.price }
            } catch {
                products = products ?? []
                trouble = error.localizedDescription
            }
        }
    }

    /// Who has the plan can buy a second one once the credit of this month is used up.
    private func offer(_ plan: RelayAccount.Plan, of account: RelayAccount, at shop: URL) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(plan.gb.formatted()) GB every month").font(.system(size: 15, weight: .semibold))
                Text(account.hasPlan == true ? "You have this plan." : "\(plan.costs) a month. Cancel any time.").font(.system(size: 13)).foregroundStyle(Palette.quiet)
            }
            Spacer()
            if account.hasPlan == true { Link("Manage", destination: plan.manage).buttonStyle(Secondary()) }
            if account.hasPlan != true || !account.canShow {
                Button { cinema.pay(at: shop) } label: { Label(account.hasPlan == true ? "Add another" : "Subscribe", systemImage: "arrow.up.right") }.buttonStyle(Primary())
            }
        }
        .padding([.vertical, .trailing], 12).padding(.leading, 16).background(Palette.panel, in: .rect(cornerRadius: 14)).overlay(RoundedRectangle(cornerRadius: 14).stroke(Palette.hairline))
    }

    private var allowance: String { cinema.account?.free.map { $0 > 0 ? " You get \($0.formatted()) GB for free every 30 days." : "" } ?? "" }

    private func buy(_ product: Product) {
        isBuying = true
        trouble = nil
        Task {
            do { try await cinema.buy(product) } catch { trouble = error.localizedDescription }
            isBuying = false
        }
    }
}

extension Int {
    /// Credit is shown in GB with one decimal: 4.9 GB.
    var credit: String { (Double(Swift.max(0, self)) / 1e9).formatted(.number.precision(.fractionLength(self < 100_000_000_000 ? 1 : 0))) + " GB" }
}
