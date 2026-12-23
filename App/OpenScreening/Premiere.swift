import AppKit
import ScreeningKit
import SwiftUI

/// The film is on its way, or just arrived.
struct Premiere: View {
    @Bindable var cinema: Cinema
    let draft: Draft
    @State private var copied: String?

    var body: some View {
        VStack(spacing: 28) {
            ZStack {
                Color.black
                if let poster = draft.poster {
                    Image(nsImage: poster).resizable().aspectRatio(contentMode: .fit)
                        .saturation(share < 1 ? 0.15 : 1).brightness(share < 1 ? -0.12 : 0)
                }
            }
            .aspectRatio(max(0.9, Double(draft.info.width) / Double(max(draft.info.height, 1))), contentMode: .fit)
            .clipShape(.rect(cornerRadius: 14))
            .shadow(color: isDone ? Palette.bulb.opacity(0.4) : .black.opacity(0.35), radius: isDone ? 60 : 28, y: isDone ? 0 : 12)
            .frame(maxWidth: 620, maxHeight: 350)
            Group {
                switch cinema.job {
                case .converting: working("Converting", "On this Mac's video chip")
                case .uploading: working("Uploading", "Locked before it leaves this Mac")
                case .done(let film): done(film)
                case .failed(let why): failed(why)
                case nil: EmptyView()
                }
            }
            .frame(maxWidth: 620)
        }
        .padding(.horizontal, 36).padding(.bottom, 44)
        .animation(.smooth(duration: 0.6), value: isDone)
    }

    private var isDone: Bool { if case .done = cinema.job { true } else { false } }
    private var share: Double {
        switch cinema.job {
        case .converting(let p): draft.place == .mac ? p * 0.999 : p / 2
        case .uploading(let p): 0.5 + p * 0.499
        default: 1
        }
    }

    private func working(_ title: String, _ line: String) -> some View {
        VStack(spacing: 20) {
            Marquee(share: share)
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.system(size: 22, weight: .bold)).tracking(-0.4)
                Text(line).font(.system(size: 13)).foregroundStyle(Palette.quiet)
                Spacer()
                Text(share, format: .percent.precision(.fractionLength(0))).font(.system(size: 22, weight: .bold).monospacedDigit())
            }
            Button("Cancel") { cinema.cancel() }.buttonStyle(Secondary())
        }
    }

    private func done(_ film: Film) -> some View {
        VStack(spacing: 18) {
            VStack(spacing: 6) {
                Text("Your film is showing").font(.system(size: 30, weight: .bold)).tracking(-0.7)
                if film.place == .mac { Text("It plays from this Mac: keep the Mac awake and the app open. You can close the window.").foregroundStyle(Palette.quiet) }
            }
            row("link", cinema.library.link(film).absoluteString, "Copy link", large: true)
            if case .password = draft.access { row("lock", draft.password, "Copy password") }
            HStack(spacing: 10) {
                Link(destination: cinema.library.link(film)) { Text("Open the page") }.buttonStyle(Secondary())
                Button(copied == "embed" ? "Copied" : "Copy embed code") { copy(cinema.embedCode(film), "embed") }.buttonStyle(Secondary())
                Button("Done") { cinema.close() }.buttonStyle(Secondary())
            }
        }
    }

    private func row(_ icon: String, _ text: String, _ action: String, large: Bool = false) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(Palette.quiet)
            Text(text).font(.system(size: 14)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            Spacer(minLength: 8)
            if large {
                Button(copied == text ? "Copied" : action) { copy(text, text) }.buttonStyle(Primary())
            } else {
                Button(copied == text ? "Copied" : action) { copy(text, text) }.buttonStyle(Secondary())
            }
        }
        .padding(.leading, 16).padding(6)
        .background(Palette.panel, in: .capsule).overlay(Capsule().stroke(Palette.hairline))
    }

    private func failed(_ why: String) -> some View {
        VStack(spacing: 14) {
            Text("The film is not online").font(.system(size: 26, weight: .bold)).tracking(-0.5)
            Text(why).foregroundStyle(Palette.bad).multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button("Try again") { cinema.retry() }.buttonStyle(Primary())
                Button("Change something") { cinema.job = nil }.buttonStyle(Secondary())
            }
        }
    }

    private func copy(_ text: String, _ name: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = name
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            if copied == name { copied = nil }
        }
    }
}
