import ScreeningKit
import SwiftUI

struct StorageSheet: View {
    @Bindable var cinema: Cinema
    @State private var form = StorageForm()
    @State private var secret = ""
    @State private var isChecking = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Connect your storage").font(.system(size: 24, weight: .bold)).tracking(-0.5)
                Text("Films go straight from this Mac to a bucket in your own account.").foregroundStyle(Palette.quiet)
            }
            Choice(options: StorageForm.Provider.allCases.map { ($0, $0.rawValue) }, selection: $form.provider)
            VStack(alignment: .leading, spacing: 9) {
                ForEach(Array(form.provider.steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("\(index + 1)").font(.system(size: 12, weight: .bold)).foregroundStyle(Palette.bulbText).frame(width: 12)
                        Text(LocalizedStringKey(step)).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let link = form.provider.console {
                    Link(destination: link) { Label("Open \(form.provider.rawValue)", systemImage: "arrow.up.right") }
                        .buttonStyle(Secondary()).padding(.top, 3)
                }
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.panel, in: .rect(cornerRadius: 12)).overlay(RoundedRectangle(cornerRadius: 12).stroke(Palette.hairline))
            Field(name: "Address of the storage", text: $form.endpoint, hint: form.provider.endpointHint)
            HStack(spacing: 12) {
                Field(name: "Bucket", text: $form.bucket, hint: "films")
                Field(name: "Public address of the bucket", text: $form.publicBase, hint: "https://films.example.com")
            }
            HStack(spacing: 12) {
                Field(name: "Access key", text: $form.accessKey)
                Field(name: "Secret key", text: $secret, secret: true)
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").font(.system(size: 13)).foregroundStyle(Palette.bad)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if cinema.relay == nil {
                    Text("Or show films from this Mac.").font(.system(size: 12)).foregroundStyle(Palette.quiet)
                    Button("Connect a relay") { cinema.sheet = .relay }.buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.bulbText)
                } else {
                    Text("The secret key stays in this Mac's keychain.").font(.system(size: 12)).foregroundStyle(Palette.quiet)
                }
                Spacer()
                Button("Cancel") { cinema.sheet = nil }.buttonStyle(Secondary()).keyboardShortcut(.cancelAction)
                Button(isChecking ? "Testing…" : "Test and connect", action: connect)
                    .buttonStyle(Primary()).keyboardShortcut(.defaultAction).disabled(!form.isComplete || secret.isEmpty || isChecking)
            }
        }
        .padding(28).frame(width: 620)
        .background(Palette.wall).foregroundStyle(Palette.ink)
        .onAppear { form = cinema.form }
    }

    private func connect() {
        isChecking = true
        problem = nil
        Task {
            do { try await cinema.connect(form, secret: secret) } catch { problem = error.localizedDescription }
            isChecking = false
        }
    }
}
