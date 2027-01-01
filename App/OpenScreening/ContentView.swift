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
            .overlay(alignment: .bottom) { if let name = cinema.opening { Opening(name: name) } }
        }
        .background(Palette.wall)
        .background(WindowSetup())
        .foregroundStyle(Palette.ink)
        .tint(Palette.bulbText)
        .ignoresSafeArea()
        .animation(.smooth(duration: 0.35), value: cinema.draft?.original.film)
        .animation(.smooth(duration: 0.35), value: cinema.job == nil)
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first else { return false }
            Task { await cinema.open(url) }
            return true
        } isTargeted: { isTargeted = $0 }
        .fileImporter(isPresented: $isChoosing, allowedContentTypes: [.movie]) {
            if case .success(let url) = $0 { Task { await cinema.open(url) } }
        }
        .sheet(item: $cinema.sheet) { sheet in
            switch sheet {
            case .storage: StorageSheet(cinema: cinema)
            case .credit: CreditSheet(cinema: cinema)
            case .relay: RelaySheet(cinema: cinema)
            case .account: AccountSheet(cinema: cinema)
            }
        }
        .alert(cinema.message ?? "", isPresented: Binding(get: { cinema.message != nil }, set: { if !$0 { cinema.message = nil } })) {}
        #if DEBUG
        .task { await Debug.run(cinema) }
        #endif
    }
}

/// Says that a film is being read. Most films are open before it shows.
struct Opening: View {
    let name: String
    @State private var isShown = false

    var body: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text("Opening \(name)").font(.system(size: 13, weight: .medium)).lineLimit(1).truncationMode(.middle)
        }
        .padding(.horizontal, 18).frame(height: 42).frame(maxWidth: 460).fixedSize(horizontal: true, vertical: false)
        .background(Palette.panel, in: .capsule).overlay(Capsule().stroke(Palette.hairline))
        .shadow(color: .black.opacity(0.18), radius: 14, y: 5)
        .padding(.bottom, 26).opacity(isShown ? 1 : 0)
        .task { try? await Task.sleep(for: .milliseconds(500)); withAnimation(.smooth) { isShown = true } }
    }
}

struct TopBar: View {
    @Bindable var cinema: Cinema
    @State private var updates = Updates.standard()

    var body: some View {
        HStack(spacing: 14) {
            if cinema.draft != nil, cinema.job == nil {
                Button { cinema.close() } label: { Label("Films", systemImage: "chevron.left") }.buttonStyle(Secondary())
            } else if cinema.draft == nil, let newer = updates.newer, let site = updates.site {
                Link("Get version \(newer)", destination: site).buttonStyle(Secondary())
            }
            Spacer()
            if cinema.relay != nil {
                Button { cinema.sheet = cinema.ownRelay == nil ? .credit : .relay } label: {
                    HStack(spacing: 8) {
                        if !cinema.shown.isEmpty { light(cinema.relayState.isOnline && cinema.account?.canShow != false) }
                        Text(!cinema.shown.isEmpty && !cinema.relayState.isOnline ? "Offline" : cinema.account?.left.map { "\($0.credit) left" } ?? cinema.ownRelay?.host() ?? "Credit").monospacedDigit()
                    }
                }
                .buttonStyle(Secondary()).disabled(cinema.isWorking)
            }
            // With a relay, a storage is an extra: it shows up here once there is one.
            if cinema.relay == nil || cinema.storage != nil {
                Button { cinema.sheet = .storage } label: {
                    HStack(spacing: 8) {
                        light(cinema.storage != nil)
                        Text(cinema.storage == nil ? "Connect storage" : "\(cinema.form.provider.rawValue) · \(cinema.form.bucket)")
                    }
                }
                .buttonStyle(Secondary()).disabled(cinema.isWorking)
            }
        }
        .padding(.leading, 98).padding(.trailing, 18).frame(height: 52)
        .task { await updates.watch() }
        .overlay { Text("OpenScreening").font(.system(size: 13, weight: .semibold)).foregroundStyle(Palette.quiet) }
    }

    private func light(_ isGood: Bool) -> some View { Circle().fill(isGood ? Palette.good : Palette.bad).frame(width: 7, height: 7) }
}

// MARK: Home

struct Foyer: View {
    @Bindable var cinema: Cinema
    let isTargeted: Bool
    let choose: () -> Void

    var body: some View {
        if cinema.films.isEmpty {
            DropScreen(isTargeted: isTargeted, staysHere: cinema.relay != nil, choose: choose)
                .frame(maxWidth: 820).padding(.horizontal, 40).padding(.bottom, 40)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Your films").font(.system(size: 30, weight: .bold)).tracking(-0.6)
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
    let staysHere: Bool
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
                    Text(staysHere ? "Get a link to share. The film stays on this Mac." : "Get a page to share, on storage you own.").font(.system(size: 16)).opacity(0.7)
                    Button("Choose a file", action: choose)
                        .buttonStyle(.plain).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 22).frame(height: 44).background(Color(0x151517), in: .capsule).padding(.top, 10)
                }
                .foregroundStyle(Color(0x151517))
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .scaleEffect(isTargeted ? 1.015 : 1)
            .animation(.smooth, value: isTargeted)
            HStack(spacing: 30) {
                step("film", "Ready in minutes")
                step("lock", "Locked before it leaves")
                if staysHere { step("play.circle", "Plays in any browser") } else { step("externaldrive.badge.icloud", "Stored where you decide") }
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
    @State private var isOffering = false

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
                        VStack(spacing: 8) {
                            Image(systemName: "play.fill").font(.system(size: 20)).offset(x: 2).frame(width: 56, height: 56).background(.white.opacity(0.22), in: .circle)
                            Text("Watch in the browser").font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(.white)
                    }
                }
                .clipShape(.rect(cornerRadius: 12))
                .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
                .contentShape(.rect(cornerRadius: 12))
                .onHover { isHovered = $0 }
                .onTapGesture(perform: watch)
                .accessibilityElement(children: .ignore).accessibilityLabel("Watch \(film.title) in the browser").accessibilityAddTraits(.isButton).accessibilityAction(.default, watch)
            HStack(alignment: .top, spacing: 8) { about; Spacer(minLength: 0); buttons }
        }
        .animation(.easeOut(duration: 0.15), value: isHovered)
        .contextMenu { actions }
        .sheet(isPresented: $isReading) { NotesSheet(library: cinema.library, film: film) }
        .sheet(isPresented: $isOffering) { DownloadsSheet(cinema: cinema, film: film) }
        .sheet(isPresented: $isChanging) { AudienceSheet(cinema: cinema, film: film) }
        .confirmationDialog("Delete “\(film.title)”?", isPresented: $isRemoving) {
            Button("Delete", role: .destructive) { Task { await cinema.remove(film) } }
        } message: {
            Text(film.place == .mac ? "The link stops working, and the locked copy on this Mac is deleted. Your original file stays." : "The link stops working, and the film is deleted from your storage. Your original file stays.")
        }
    }

    private var about: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(film.title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
            TimelineView(.periodic(from: .now, by: 5)) { time in
                HStack(spacing: 5) {
                    if cinema.isWatched(film, at: time.date) {
                        Circle().fill(Palette.good).frame(width: 7, height: 7)
                        Text("Someone is watching").foregroundStyle(Palette.ink)
                    } else if let growth = cinema.growth, growth.film == film.id {
                        Text("Making more versions, \(growth.share, format: .percent.precision(.fractionLength(0)))")
                    } else {
                        Image(systemName: film.kind.icon).imageScale(.small)
                        Text("\(film.kind.name) · \(film.bytes.fileSize)")
                    }
                }
                .lineLimit(1).help(film.place == .mac ? "Plays from this Mac" : "Plays from your storage")
                .font(.system(size: 12)).foregroundStyle(Palette.quiet)
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: 6) {
            Button(isCopied ? "Copied" : "Copy link", action: copy).buttonStyle(Secondary())
            Menu { actions } label: { Image(systemName: "ellipsis").frame(width: 34, height: 34).background(Palette.ink.opacity(0.07), in: .circle).contentShape(.circle) }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().accessibilityLabel("More for \(film.title)")
        }
    }

    @ViewBuilder private var actions: some View {
        Button("Watch in the Browser", action: watch)
        Button("Copy Link", action: copy)
        ShareLink("Share Link…", item: cinema.library.link(film), subject: Text(film.title))
        Button("Copy Code for a Website") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(cinema.embedCode(film), forType: .string)
        }
        Divider()
        Button("Change Who Can Watch…") { isChanging = true }
        Button("Add Files to Download…") { isOffering = true }
        Button("Notes from Viewers…") { isReading = true }
        Divider()
        Button("Delete…", role: .destructive) { isRemoving = true }
    }

    private func watch() { NSWorkspace.shared.open(cinema.library.link(film)) }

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
