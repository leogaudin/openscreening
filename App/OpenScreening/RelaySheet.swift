import ScreeningKit
import SwiftUI

/// Sends films through a relay that the user runs.
struct RelaySheet: View {
    @Bindable var cinema: Cinema
    @State private var address = ""
    @State private var key = ""
    @State private var isChecking = false
    @State private var problem: String?

    static let guide = URL(string: "https://github.com/leogaudin/openscreening/tree/main/relay")!

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Your own relay").font(.system(size: 24, weight: .bold)).tracking(-0.5)
                Text("It passes films from this Mac to your viewers. It keeps nothing, and you need no credit.").foregroundStyle(Palette.quiet).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 16) {
                Text("Set it up in your Cloudflare account or on a server. Then enter its address and key here.").font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Link(destination: Self.guide) { Label("Open the guide", systemImage: "arrow.up.right") }.buttonStyle(Secondary())
            }
            .padding(16).background(Palette.panel, in: .rect(cornerRadius: 12)).overlay(RoundedRectangle(cornerRadius: 12).stroke(Palette.hairline))
            Field(name: "Address", text: $address, hint: "https://openscreening-relay.example.workers.dev")
            Field(name: "Access key", text: $key, secret: true)
            if !cinema.shown.isEmpty {
                Label("The links to films on this Mac will change. Send your viewers the new ones.", systemImage: "link").font(.system(size: 13)).foregroundStyle(Palette.quiet)
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").font(.system(size: 13)).foregroundStyle(Palette.bad).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if cinema.ownRelay != nil {
                    Button(cinema.officialRelay == nil ? "Disconnect" : "Use our relay again") { move { try await cinema.leaveOwnRelay() } }
                        .buttonStyle(Secondary()).disabled(isChecking || (cinema.officialRelay == nil && !cinema.shown.isEmpty))
                        .help(cinema.officialRelay == nil && !cinema.shown.isEmpty ? "Remove the films that are shown from this Mac first." : "")
                }
                Spacer()
                Button("Cancel") { cinema.sheet = nil }.buttonStyle(Secondary()).keyboardShortcut(.cancelAction)
                Button(isChecking ? "Testing…" : "Test and connect") { move { try await cinema.connect(relay: address, key: key) } }
                    .buttonStyle(Primary()).keyboardShortcut(.defaultAction).disabled(address.isEmpty || key.isEmpty || isChecking)
            }
        }
        .padding(28).frame(width: 560).background(Palette.wall).foregroundStyle(Palette.ink)
        .onAppear { (address, key) = (cinema.ownRelay?.absoluteString ?? "", cinema.ownRelayKey ?? "") }
    }

    private func move(_ work: @escaping () async throws -> Void) {
        isChecking = true
        problem = nil
        Task {
            do { try await work() } catch { problem = error.localizedDescription }
            isChecking = false
        }
    }
}
