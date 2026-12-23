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
                Text(cinema.account.map { $0.balance.credit + " left" } ?? "Credit").font(.system(size: 28, weight: .bold)).tracking(-0.6).contentTransition(.numericText())
                if let why = cinema.account?.blocked {
                    Text("The relay doesn't show films from this Mac any more: \(why)").foregroundStyle(Palette.bad).fixedSize(horizontal: false, vertical: true)
                } else if let account = cinema.account {
                    Text(account.balance > 0 ? "Enough for about \(max(1, Int(Double(account.balance) / Self.viewing))) viewings of a 10-minute film." : "Viewers can't open your films until you add credit.")
                        .foregroundStyle(account.balance > 0 ? Palette.quiet : Palette.bad)
                }
            }
            Text("Films on this Mac reach your viewers through our relay. It passes them on and keeps nothing. It can't open private films. What it sends to viewers uses up your credit. Credit never expires.")
                .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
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
            if let trouble { Text(trouble).font(.system(size: 13)).foregroundStyle(Palette.bad).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Text("Your own storage needs no credit.").font(.system(size: 12)).foregroundStyle(Palette.quiet)
                Button("Connect storage") { cinema.isBuying = false; cinema.isSettingUp = true }.buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.bulbText)
                Spacer()
                Button("Done") { cinema.isBuying = false }.buttonStyle(Secondary()).keyboardShortcut(.cancelAction)
            }
        }
        .padding(28).frame(width: 480).background(Palette.wall).foregroundStyle(Palette.ink)
        .animation(.smooth, value: cinema.account?.balance)
        .task {
            guard let relay = cinema.relay else { return }
            do {
                let account = try await relay.account()
                cinema.account = account
                products = try await Product.products(for: account.products.keys).sorted { $0.price < $1.price }
            } catch {
                products = products ?? []
                trouble = error.localizedDescription
            }
        }
    }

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
