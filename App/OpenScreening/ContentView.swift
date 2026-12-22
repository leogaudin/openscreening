import ScreeningKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Bindable var cinema: Cinema
    @State private var isTargeted = false
    @State private var isChoosing = false

    var body: some View {
        VStack(spacing: 0) {
            TopBar(cinema: cinema)
            ZStack {
                if cinema.job != nil, let draft = cinema.draft {
                    Premiere(cinema: cinema, draft: draft).transition(.opacity)
                } else if cinema.draft != nil {
                    Composer(cinema: cinema).transition(.opacity.combined(with: .offset(y: 14)))
                } else {
                    Foyer(cinema: cinema, isTargeted: isTargeted, choose: { isChoosing = true }).transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Palette.wall)
        .background(WindowSetup())
        .foregroundStyle(Palette.ink)
        .tint(Palette.bulbText)
        .ignoresSafeArea()
        .animation(.smooth(duration: 0.35), value: cinema.draft?.source)
        .animation(.smooth(duration: 0.35), value: cinema.job == nil)
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first else { return false }
            Task { await cinema.open(url) }
            return true
        } isTargeted: { isTargeted = $0 }
        .fileImporter(isPresented: $isChoosing, allowedContentTypes: [.movie]) {
            if case .success(let url) = $0 { Task { await cinema.open(url) } }
        }
        .sheet(isPresented: $cinema.isSettingUp) { StorageSheet(cinema: cinema) }
        .alert(cinema.message ?? "", isPresented: Binding(get: { cinema.message != nil }, set: { if !$0 { cinema.message = nil } })) {}
        #if DEBUG
        .task { await Debug.run(cinema) }
        #endif
    }
}

struct TopBar: View {
    @Bindable var cinema: Cinema

    var body: some View {
        HStack(spacing: 14) {
            if cinema.draft != nil, cinema.job == nil {
                Button { cinema.close() } label: { Label("Films", systemImage: "chevron.left") }.buttonStyle(Secondary())
            }
            Spacer()
            Button { cinema.isSettingUp = true } label: {
                HStack(spacing: 8) {
                    Circle().fill(cinema.storage == nil ? Palette.bad : Color(0x4FB477)).frame(width: 7, height: 7)
                    Text(cinema.storage == nil ? "Connect storage" : "\(cinema.form.provider.rawValue) · \(cinema.form.bucket)")
                }
            }
            .buttonStyle(Secondary()).disabled(cinema.isWorking)
        }
        .padding(.leading, 98).padding(.trailing, 18).frame(height: 52)
        .overlay { Text("OpenScreening").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.quiet) }
    }
}

// MARK: Home

struct Foyer: View {
    @Bindable var cinema: Cinema
    let isTargeted: Bool
    let choose: () -> Void

    var body: some View {
        if cinema.films.isEmpty {
            DropScreen(isTargeted: isTargeted, choose: choose)
                .frame(maxWidth: 820).padding(.horizontal, 40).padding(.bottom, 40)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Now showing").font(.system(size: 30, weight: .bold)).tracking(-0.6)
                        Text("\(cinema.films.count) films, \(cinema.films.reduce(0) { $0 + $1.bytes }.fileSize)").foregroundStyle(Palette.quiet)
                        Spacer()
                        Button("Add a film", action: choose).buttonStyle(Primary())
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 270), spacing: 22)], spacing: 28) {
                        ForEach(cinema.films) { FilmCard(cinema: cinema, film: $0) }
                    }
                }
                .padding(.horizontal, 36).padding(.top, 14).padding(.bottom, 40)
            }
            .overlay {
                if isTargeted {
                    RoundedRectangle(cornerRadius: 18).stroke(Palette.bulb, lineWidth: 3).padding(12).allowsHitTesting(false)
                }
            }
        }
    }
}

/// An empty cinema screen, lit from the projector, waiting for a film.
struct DropScreen: View {
    let isTargeted: Bool
    let choose: () -> Void

    var body: some View {
        VStack(spacing: 34) {
            ZStack {
                // White light, falling off towards the corners like a projector's.
                RoundedRectangle(cornerRadius: 8)
                    .fill(RadialGradient(stops: [.init(color: .white, location: 0), .init(color: Color(0xFBFBFA), location: 0.45), .init(color: Color(0xD9DADC), location: 1)],
                                         center: .center, startRadius: 0, endRadius: 560))
                    .shadow(color: .white.opacity(isTargeted ? 0.5 : 0.2), radius: isTargeted ? 90 : 60)
                    .shadow(color: .black.opacity(0.12), radius: 20, y: 8)
                if isTargeted { RoundedRectangle(cornerRadius: 8).strokeBorder(Palette.bulb, lineWidth: 4) }
                VStack(spacing: 14) {
                    Text("Drop a film").font(.system(size: 44, weight: .bold)).tracking(-1.2)
                    Text("Get a page to share, on storage you own.").font(.system(size: 16)).opacity(0.7)
                    Button("Choose a file", action: choose)
                        .buttonStyle(.plain).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 22).frame(height: 44).background(Color(0x1B1916), in: .capsule).padding(.top, 10)
                }
                .foregroundStyle(Color(0x1B1916))
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .scaleEffect(isTargeted ? 1.015 : 1)
            .animation(.smooth, value: isTargeted)
            HStack(spacing: 30) {
                step("film", "Converted on this Mac")
                step("lock", "Locked before it leaves")
                step("externaldrive.badge.icloud", "Stored where you decide")
            }
        }
    }

    private func step(_ icon: String, _ text: String) -> some View {
        Label { Text(text) } icon: { Image(systemName: icon).foregroundStyle(Palette.bulbText) }
            .font(.system(size: 13)).foregroundStyle(Palette.quiet)
    }
}

struct FilmCard: View {
    @Bindable var cinema: Cinema
    let film: Film
    @State private var isHovered = false
    @State private var isCopied = false
    @State private var isRemoving = false
    @State private var isChanging = false
    @State private var isReading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Color.clear.aspectRatio(16 / 9, contentMode: .fit)
                .overlay {
                    if let poster = cinema.poster(film) {
                        Image(nsImage: poster).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        Palette.field
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    Text(clock(film.duration)).font(.system(size: 11, weight: .semibold).monospacedDigit()).foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 3).background(.black.opacity(0.6), in: .capsule).padding(9)
                }
                .overlay {
                    if isHovered {
                        Color.black.opacity(0.45)
                        HStack(spacing: 8) {
                            Button(isCopied ? "Copied" : "Copy link", action: copy).buttonStyle(Primary())
                            Link(destination: cinema.library.link(film)) { Image(systemName: "arrow.up.right") }
                                .buttonStyle(.plain).foregroundStyle(.white).frame(width: 34, height: 34)
                                .background(.white.opacity(0.2), in: .circle).accessibilityLabel("Open the page")
                        }
                    }
                }
                .clipShape(.rect(cornerRadius: 12))
                .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
            VStack(alignment: .leading, spacing: 3) {
                Text(film.title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                HStack(spacing: 5) {
                    Image(systemName: film.kind.icon).imageScale(.small)
                    Text(film.kind.name)
                    Text("·")
                    Text(film.bytes.fileSize)
                }
                .font(.system(size: 12)).foregroundStyle(Palette.quiet)
            }
        }
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.15), value: isHovered)
        .contextMenu {
            Button("Copy Link", action: copy)
            Button("Copy Embed Code") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(cinema.embedCode(film), forType: .string)
            }
            Button("Notes…") { isReading = true }
            Button("Who Can Watch…") { isChanging = true }
            Divider()
            Button("Take Offline…", role: .destructive) { isRemoving = true }
        }
        .sheet(isPresented: $isReading) { NotesSheet(library: cinema.library, film: film) }
        .sheet(isPresented: $isChanging) { AudienceSheet(cinema: cinema, film: film) }
        .confirmationDialog("Take “\(film.title)” offline?", isPresented: $isRemoving) {
            Button("Take Offline", role: .destructive) { Task { await cinema.remove(film) } }
        } message: {
            Text("The page and the video are deleted from your storage. Your original file stays.")
        }
    }

    private func copy() {
        cinema.copyLink(film)
        isCopied = true
        Task {
            try? await Task.sleep(for: .seconds(1.6))
            isCopied = false
        }
    }
}

/// An empty toolbar gives the window the taller title bar, with its three buttons in line with ours.
private struct WindowSetup: NSViewRepresentable {
    private final class Probe: NSView {
        override func viewDidMoveToWindow() {
            guard let window, window.toolbar == nil else { return }
            window.toolbar = NSToolbar()
            window.toolbarStyle = .unified
            window.titlebarSeparatorStyle = .none
        }
    }

    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ view: NSView, context: Context) {}
}
