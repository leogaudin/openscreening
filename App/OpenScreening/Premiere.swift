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
            .onTapGesture { if case .done(let film) = cinema.job { NSWorkspace.shared.open(cinema.library.link(film)) } }
            Group {
                switch cinema.job {
                case .converting: draft.keeps ? working("Preparing", "The picture stays as it is") : working("Converting", "On this Mac's video chip")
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
        let link = cinema.library.link(film)
        return VStack(spacing: 20) {
            VStack(spacing: 6) {
                Text("Your film is showing").font(.system(size: 30, weight: .bold)).tracking(-0.7)
                Text(whoCanWatch).foregroundStyle(Palette.quiet)
                if let later { Text(later).foregroundStyle(Palette.quiet) }
                if film.place == .mac { Text("It plays from this Mac: keep the Mac awake and the app open. You can close the window.").foregroundStyle(Palette.quiet) }
            }
            HStack(spacing: 10) {
                Button(copied == "link" ? "Copied" : "Copy link") { copy(link.absoluteString, "link") }.buttonStyle(Primary())
                ShareLink(item: link, subject: Text(film.title)) { Label("Share", systemImage: "square.and.arrow.up") }.buttonStyle(Secondary())
                Link(destination: link) { Text("Watch in the browser") }.buttonStyle(Secondary())
                Button("Done") { cinema.close() }.buttonStyle(Secondary())
            }
            if case .password = draft.access { password }
        }
    }

    /// What is still to come.
    private var later: String? {
        guard case .done(let film) = cinema.job, let growth = cinema.growth, growth.film == film.id else { return nil }
        let time = growth.left.map { "in about \(Duration.seconds(max(60, $0)).formatted(.units(allowed: [.hours, .minutes], width: .wide)))" } ?? "later"
        return draft.original.isForNewDevices ? "It plays on most devices now, and on all of them \(time)." : "It plays now. Smaller versions for slow connections come \(time)."
    }

    private var whoCanWatch: String {
        switch draft.access {
        case .link: "Anyone with the link can watch."
        case .password: "Viewers need the link and the password."
        case .open: "Anyone can watch."
        }
    }

    private var password: some View {
        HStack(spacing: 12) {
            Image(systemName: "lock").foregroundStyle(Palette.quiet)
            Text(draft.password).font(.system(size: 14)).textSelection(.enabled)
            Button(copied == "password" ? "Copied" : "Copy password") { copy(draft.password, "password") }.buttonStyle(Secondary())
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
                Button("Back") { cinema.job = nil }.buttonStyle(Secondary())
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
