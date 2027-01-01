#if DEBUG
import AppKit
@testable import ScreeningKit
import SwiftUI

/// Opens the app in a given state and takes a picture of its window:
///
///     OpenScreening -debugStage foyer|empty|compose|opened|password|converting|done|failed|storage|notes|audience|downloads|credit|relay|account
///                   -debugFilm <file> -debugFilms <folder> -debugSnapshot <name> -debugSize 1120x740 -appearance dark|light
///                   -debugStart YES to really convert and show, with the storage from the S3_ variables or the relay from RELAY_URL
///                   -debugOwnRelay <address> -debugOwnKey <key> to move the films to another relay and back again
///                   -debugAccount <key> to change to the account of another Mac
///                   -debugShop apple for the version from the App Store
///                   -debugSite <address> where version.json says which version is the newest
///                   -debugPlay YES to play the film before it is shared
///                   -debugGrow YES to wait until the film has all its versions
///                   -debugStay YES to close the window afterwards and keep running
///                   -debugUnseen YES to draw in a window that never opens: the only way while the screen is locked
///
/// Files are read from and written to the app's own temporary folder. Debug builds only.
@MainActor
enum Debug {
    private static let temporary = URL(fileURLWithPath: NSTemporaryDirectory())

    /// A library that never touches the real one, the keychain or the settings.
    static func cinema() throws -> Cinema? {
        guard let stage = UserDefaults.standard.string(forKey: "debugStage") else { return nil }
        let folder = temporary.appending(path: "debug-library-\(UUID().uuidString)")
        let secrets = ShortMemory()
        let relay = ProcessInfo.processInfo.environment["RELAY_URL"].flatMap(URL.init(string:))
        let settings = UserDefaults(suiteName: "debug") ?? .standard
        settings.removePersistentDomain(forName: "debug")
        let cinema = try Cinema(folder: folder, secrets: secrets, settings: settings, officialRelay: relay, ownRelay: nil, isFromAppStore: UserDefaults.standard.string(forKey: "debugShop") == "apple")
        let e = ProcessInfo.processInfo.environment
        // With a relay, most people have no storage.
        if stage != "empty", relay == nil || e["S3_ENDPOINT"] != nil {
            cinema.form = StorageForm(provider: e["S3_ENDPOINT"] == nil ? .cloudflare : .other, endpoint: e["S3_ENDPOINT"] ?? "https://demo.r2.cloudflarestorage.com",
                                      region: e["S3_REGION"] ?? "auto", bucket: e["S3_BUCKET"] ?? "films", accessKey: e["S3_ACCESS_KEY"] ?? "demo",
                                      publicBase: e["PUBLIC_URL"] ?? "https://films.example.com")
            secrets.save(Data((e["S3_SECRET_KEY"] ?? "demo").utf8), for: "storage")
        } else {
            cinema.form = StorageForm()
        }
        return cinema
    }

    private static var unseen: (window: NSWindow, cinema: Cinema)?
    private static var isRunning = false
    static var isUnseen: Bool { UserDefaults.standard.bool(forKey: "debugUnseen") }

    static func runUnseen() -> Cinema? {
        guard let cinema = try? cinema() else { return nil }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 740), styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: UserDefaults.standard.string(forKey: "appearance") == "light" ? .aqua : .darkAqua)
        window.contentView = NSHostingView(rootView: ContentView(cinema: cinema))
        unseen = (window, cinema)
        Task { await run(cinema) }
        return cinema
    }

    static func run(_ cinema: Cinema) async {
        let defaults = UserDefaults.standard
        guard isUnseen ? unseen?.cinema === cinema : true, !isRunning else { return }
        isRunning = true
        guard let stage = defaults.string(forKey: "debugStage") else { return }
        if let size = defaults.string(forKey: "debugSize")?.split(separator: "x").compactMap({ Double($0) }), size.count == 2 {
            NSApp.windows.first { $0.isVisible }?.setContentSize(CGSize(width: size[0], height: size[1]))
        }
        if ["foyer", "notes", "audience", "downloads", "relay"].contains(stage), let folder = defaults.string(forKey: "debugFilms") { await fill(cinema, from: URL(fileURLWithPath: folder)) }
        if let film = defaults.string(forKey: "debugFilm") {
            await cinema.open(URL(fileURLWithPath: film))
            if let title = defaults.string(forKey: "debugTitle") { cinema.draft?.title = title }
            cinema.draft?.by = defaults.string(forKey: "debugBy") ?? ""
            cinema.draft?.isUntouched = defaults.bool(forKey: "debugUntouched")
        }
        // With a film from the Finder: open -a OpenScreening.app film.mkv --args -debugStage opened …
        while stage == "opened", cinema.draft == nil, cinema.message == nil { try? await Task.sleep(for: .milliseconds(100)) }
        switch stage {
        case "password": cinema.draft?.kind = .password
        case "converting": cinema.job = .converting(0.62)
        case "failed": cinema.job = .failed("The access key may not write to this bucket.")
        case "storage", "credit", "relay", "account": cinema.sheet = Cinema.Sheet(rawValue: stage)
        case "paying":
            cinema.account = try? await cinema.relay?.account()
            cinema.sheet = .credit
            cinema.waitForPayment()
            if defaults.bool(forKey: "debugStay") { await cinema.payment?.value }
        case "done":
            let slug = "the-long-way-home-7fk2mq9x"
            cinema.job = .done(Film(id: UUID(), slug: slug, title: cinema.draft?.title ?? "", kind: .open, duration: 60, bytes: 90_000_000,
                                    page: URL(string: "https://films.example.com/\(slug)")!, added: Date(), place: .storage))
        default: break
        }
        if defaults.bool(forKey: "debugStart") {
            cinema.start()
            while cinema.isWorking { try? await Task.sleep(for: .milliseconds(200)) }
            let text: String
            switch cinema.job {
            case .done(let film): text = "done " + cinema.library.link(film).absoluteString
            case .failed(let why): text = "failed " + why
            default: text = "stopped " + (cinema.message ?? "without a reason")
            }
            try? text.write(to: temporary.appending(path: "debug-result.txt"), atomically: true, encoding: .utf8)
            if defaults.bool(forKey: "debugGrow") {
                try? await Task.sleep(for: .seconds(1))
                while !cinema.library.promised.isEmpty { try? await Task.sleep(for: .milliseconds(200)) }
                try? (text + "\ngrown").write(to: temporary.appending(path: "debug-result.txt"), atomically: true, encoding: .utf8)
            }
            if defaults.bool(forKey: "debugStay") {
                cinema.close()
                return NSApp.windows.filter(\.isVisible).forEach { $0.close() }
            }
        }
        if let own = defaults.string(forKey: "debugOwnRelay") { await changeRelay(of: cinema, to: own, key: defaults.string(forKey: "debugOwnKey") ?? "") }
        if let key = defaults.string(forKey: "debugAccount") { await changeAccount(of: cinema, to: key) }
        guard let name = defaults.string(forKey: "debugSnapshot") else { return }
        try? await Task.sleep(for: .milliseconds(1800))
        if let film = cinema.films.first, ["notes", "audience", "downloads"].contains(stage) {
            let sample = "0:02.40 The title is too small on a phone\n0:05.10 Love this shot, can it stay a second longer?\n— Anna\n0:09.80 Music comes in too early\n— Bo"
            try? cinema.library.save(Note.parse(sample), for: film)
            if stage == "downloads", cinema.relay != nil {
                let clip = Data(count: 1_840_000)
                for name in ["The Long Way Home, final.mov", "Subtitles.srt"] {
                    let file = temporary.appending(path: name)
                    try? (name.hasSuffix("srt") ? clip.prefix(4200) : clip).write(to: file)
                    if let now = cinema.films.first(where: { $0.id == film.id }) { try? await cinema.offer(file, with: now) { _ in } }
                }
            }
            let view = switch stage {
            case "notes": AnyView(NotesSheet(library: cinema.library, film: film))
            case "audience": AnyView(AudienceSheet(cinema: cinema, film: film))
            default: AnyView(DownloadsSheet(cinema: cinema, film: film))
            }
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.appearance = NSAppearance(named: defaults.string(forKey: "appearance") == "light" ? .aqua : .darkAqua)
            window.styleMask = [.borderless]
            window.orderFront(nil)
            try? await Task.sleep(for: .milliseconds(800))
            snapshot(name, of: window)
        } else {
            snapshot(name, of: unseen?.window ?? NSApp.windows.first { $0.isVisible })
        }
        // Without the question that people get while their films are showing.
        exit(0)
    }

    /// Goes from the credit sheet to the relay sheet, tries a wrong key, moves to the other relay and comes back.
    private static func changeRelay(of cinema: Cinema, to own: String, key: String) async {
        var steps: [String] = []
        func note(_ step: String) { steps.append("\(step): " + cinema.shown.map { cinema.library.link($0).absoluteString }.joined(separator: " ")) }
        func picture(_ name: String) async {
            try? await Task.sleep(for: .milliseconds(1500))
            snapshot(name, of: NSApp.windows.first { $0.isVisible })
        }
        for sheet in [Cinema.Sheet.credit, .relay] {
            cinema.sheet = sheet
            try? await Task.sleep(for: .milliseconds(1200))
        }
        await picture("own-relay-sheet")
        note("before")
        do { try await cinema.connect(relay: own, key: key + "x") } catch { note("wrong key, \(error.localizedDescription)") }
        do {
            try await cinema.connect(relay: own, key: key)
            note("own, \(cinema.sheet == nil ? "sheet closed" : "SHEET OPEN")")
            await picture("own-relay-foyer")
            note("own, \(cinema.relayState)")
            cinema.sheet = .relay
            await picture("own-relay-again")
            try await cinema.leaveOwnRelay()
            try? await Task.sleep(for: .milliseconds(800))
            note("back, \(cinema.relayState)")
        } catch { note("FAILED \(error)") }
        try? steps.joined(separator: "\n").write(to: temporary.appending(path: "debug-result.txt"), atomically: true, encoding: .utf8)
    }

    /// Tries a broken key, then the account of another Mac.
    private static func changeAccount(of cinema: Cinema, to key: String) async {
        var steps: [String] = []
        func note(_ step: String) { steps.append("\(step): \(cinema.account?.name ?? "-") \(cinema.account?.left ?? -1) \(cinema.accountKey == key) \(cinema.relayState) " + cinema.shown.map { cinema.library.link($0).absoluteString }.joined(separator: " ")) }
        try? await Task.sleep(for: .milliseconds(1500))
        note("before")
        do { try await cinema.useAccount(key: String(key.dropLast())) } catch { note("broken key, \(error.localizedDescription)") }
        do { try await cinema.useAccount(key: key + "\n") } catch { note("FAILED \(error)") }
        try? await Task.sleep(for: .milliseconds(1500))
        note("after, \(cinema.sheet == nil ? "sheet closed" : "SHEET OPEN")")
        try? steps.joined(separator: "\n").write(to: temporary.appending(path: "debug-result.txt"), atomically: true, encoding: .utf8)
    }

    /// Films for the foyer, made from clips in a folder without uploading anything.
    private static func fill(_ cinema: Cinema, from folder: URL) async {
        let clips = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { ["mp4", "mov"].contains($0.pathExtension) }
        for (i, clip) in clips.sorted(by: { $0.path > $1.path }).enumerated() {
            guard let info = try? await Encoder.inspect(clip), let poster = try? await Studio.poster(clip, at: info.duration * 0.4), let master = try? Studio.newKey() else { continue }
            let title = clip.deletingPathExtension().lastPathComponent.replacing(#/^\d+ /#, with: "")
            let bytes = Int(info.duration * 1_450_000)
            let rendition = Rendition(file: "1080.bin", width: 1920, height: 1080, codecs: "", peak: 0, average: 0, header: Data(), pieces: [.init(offset: 0, length: bytes, duration: info.duration)])
            let details = Details(title: title, by: "", note: "", duration: info.duration, width: info.width, height: info.height, frameRate: info.frameRate, asksForNotes: true, poster: poster, captions: [], renditions: [rendition])
            let kind: Access = [.link, .password("x"), .open][i % 3]
            let ready = Prepared(slug: "demo-\(i)", folder: temporary, master: master, details: details), page = URL(string: "https://films.example.com/demo-\(i)")!
            if cinema.relay != nil, kind != .open {
                try? Data().write(to: temporary.appending(path: rendition.file))
                _ = try? cinema.library.host(ready, access: kind, page: page)
            } else {
                _ = try? cinema.library.add(ready, access: kind, page: page)
            }
        }
        cinema.reload()
    }

    private static func snapshot(_ name: String, of window: NSWindow?) {
        guard let window, let frame = (window.attachedSheet ?? window).contentView?.superview,
              let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
        frame.cacheDisplay(in: frame.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: temporary.appending(path: name + ".png"))
    }
}
#endif
