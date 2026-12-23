import ScreeningKit
import SwiftUI

/// One account for several Macs, and a way to keep it when a Mac is lost.
struct AccountSheet: View {
    @Bindable var cinema: Cinema
    @State private var key = ""
    @State private var hasCopied = false
    @State private var isChecking = false
    @State private var problem: String?
    @State private var isDeleting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Your account").font(.system(size: 24, weight: .bold)).tracking(-0.5)
                Text("Credit belongs to an account, and this key opens it. Every Mac that has the key uses the same credit.").foregroundStyle(Palette.quiet).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 16) {
                Text("Keep a copy in your password manager. If this Mac is lost, the key brings your credit back.").font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(hasCopied ? "Copied" : "Copy key") {
                    guard let mine = cinema.accountKey else { return }
                    cinema.copySecret(mine)
                    hasCopied = true
                }
                .buttonStyle(Secondary())
            }
            .padding(16).background(Palette.panel, in: .rect(cornerRadius: 12)).overlay(RoundedRectangle(cornerRadius: 12).stroke(Palette.hairline))
            Field(name: "Key from another Mac", text: $key, secret: true)
            if !key.isEmpty {
                Label("This Mac then leaves its own account. \(cinema.shown.isEmpty ? "Copy its key first if you still need it." : "Copy its key first if you still need it. The links to films on this Mac will change.")", systemImage: "info.circle")
                    .font(.system(size: 13)).foregroundStyle(Palette.quiet).fixedSize(horizontal: false, vertical: true)
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").font(.system(size: 13)).foregroundStyle(Palette.bad).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if key.isEmpty {
                    Button("Delete account…") { isDeleting = true }.buttonStyle(.plain).font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(cinema.shown.isEmpty ? Palette.bad : Palette.quiet).disabled(!cinema.shown.isEmpty || isChecking)
                        .help(cinema.shown.isEmpty ? "" : "Remove the films that are shown from this Mac first.")
                }
                Spacer()
                Button(key.isEmpty ? "Done" : "Cancel") { cinema.sheet = nil }.buttonStyle(Secondary()).keyboardShortcut(.cancelAction)
                if !key.isEmpty {
                    Button(isChecking ? "Checking…" : "Use this account", action: { change { try await cinema.useAccount(key: key) } }).buttonStyle(Primary()).keyboardShortcut(.defaultAction).disabled(isChecking)
                }
            }
        }
        .padding(28).frame(width: 520).background(Palette.wall).foregroundStyle(Palette.ink)
        .animation(.smooth, value: key.isEmpty)
        .alert("Delete this account?", isPresented: $isDeleting) {
            Button("Delete", role: .destructive) { change { try await cinema.deleteAccount() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its credit is lost, also for other Macs with this key.\(cinema.account?.seller == nil ? "" : " Your plan is not cancelled by this. Choose “Manage” next to the plan first.")")
        }
    }

    private func change(_ work: @escaping () async throws -> Void) {
        isChecking = true
        problem = nil
        Task {
            do { try await work() } catch { problem = error.localizedDescription }
            isChecking = false
        }
    }
}
