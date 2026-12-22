#if DEBUG
import AppKit
@testable import ScreeningKit
import SwiftUI

/// Opens the app in a given state and takes a picture of its window:
///
///     OpenScreening -debugStage foyer|empty|compose|password|converting|done|failed|storage|notes|audience
///                   -debugFilm <file> -debugFilms <folder> -debugSnapshot <name> -debugSize 1120x740 -appearance dark|light
///                   -debugStart YES to really convert and upload, with the storage from the S3_ variables
///
/// Files are read from and written to the app's own temporary folder. Debug builds only.
@MainActor
enum Debug {
    final class Memory: Secrets, @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [String: Data] = [:]
        func save(_ data: Data, for name: String) { lock.withLock { kept[name] = data } }
        func load(_ name: String) -> Data? { lock.withLock { kept[name] } }
        func remove(_ name: String) { lock.withLock { kept[name] = nil } }
    }

    private static let temporary = URL(fileURLWithPath: NSTemporaryDirectory())

    /// A library that never touches the real one or the keychain.
    static func cinema() throws -> Cinema? {
        guard let stage = UserDefaults.standard.string(forKey: "debugStage") else { return nil }
        let folder = temporary.appending(path: "debug-library-\(UUID().uuidString)")
        let secrets = Memory()
        let cinema = try Cinema(folder: folder, secrets: secrets)
        if stage != "empty" {
            let e = ProcessInfo.processInfo.environment
            cinema.form = StorageForm(provider: e["S3_ENDPOINT"] == nil ? .cloudflare : .other, endpoint: e["S3_ENDPOINT"] ?? "https://demo.r2.cloudflarestorage.com",
                                      region: e["S3_REGION"] ?? "auto", bucket: e["S3_BUCKET"] ?? "films", accessKey: e["S3_ACCESS_KEY"] ?? "demo",
                                      publicBase: e["PUBLIC_URL"] ?? "https://films.example.com")
            secrets.save(Data((e["S3_SECRET_KEY"] ?? "demo").utf8), for: "storage")
        } else {
            cinema.form = StorageForm()
        }
        return cinema
    }

    static func run(_ cinema: Cinema) async {
        let defaults = UserDefaults.standard
        guard let stage = defaults.string(forKey: "debugStage") else { return }
        if let size = defaults.string(forKey: "debugSize")?.split(separator: "x").compactMap({ Double($0) }), size.count == 2 {
            NSApp.windows.first { $0.isVisible }?.setContentSize(CGSize(width: size[0], height: size[1]))
        }
        if ["foyer", "notes", "audience"].contains(stage), let folder = defaults.string(forKey: "debugFilms") { await fill(cinema, from: URL(fileURLWithPath: folder)) }
        if let film = defaults.string(forKey: "debugFilm") {
            await cinema.open(URL(fileURLWithPath: film))
            cinema.draft?.title = defaults.string(forKey: "debugTitle") ?? cinema.draft?.title ?? ""
            cinema.draft?.by = defaults.string(forKey: "debugBy") ?? ""
        }
        switch stage {
        case "password": cinema.draft?.kind = .password
        case "converting": cinema.job = .converting(0.62)
        case "failed": cinema.job = .failed(Storage.Failure(status: 403, code: "AccessDenied").localizedDescription)
        case "storage": cinema.isSettingUp = true
        case "done":
            let slug = "the-long-way-home-7fk2mq9x"
            cinema.job = .done(Film(id: UUID(), slug: slug, title: cinema.draft?.title ?? "", kind: .open, duration: 60, bytes: 90_000_000,
                                    page: URL(string: "https://films.example.com/\(slug)")!, added: Date()))
        default: break
        }
        if defaults.bool(forKey: "debugStart") {
            cinema.start()
            while cinema.isWorking { try? await Task.sleep(for: .milliseconds(200)) }
            let text: String
            switch cinema.job {
            case .done(let film): text = "done " + cinema.library.link(film).absoluteString
            case .failed(let why): text = "failed " + why
            default: text = "stopped"
            }
            try? text.write(to: temporary.appending(path: "debug-result.txt"), atomically: true, encoding: .utf8)
        }
        guard let name = defaults.string(forKey: "debugSnapshot") else { return }
        try? await Task.sleep(for: .milliseconds(1800))
        if let film = cinema.films.first, stage == "notes" || stage == "audience" {
            let sample = "0:02.40 The title is too small on a phone\n0:05.10 Love this shot, can it stay a second longer?\n— Anna\n0:09.80 Music comes in too early\n— Bo"
            try? cinema.library.save(Note.parse(sample), for: film)
            let view = stage == "notes" ? AnyView(NotesSheet(library: cinema.library, film: film)) : AnyView(AudienceSheet(cinema: cinema, film: film))
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.appearance = NSAppearance(named: defaults.string(forKey: "appearance") == "light" ? .aqua : .darkAqua)
            window.styleMask = [.borderless]
            window.orderFront(nil)
            try? await Task.sleep(for: .milliseconds(800))
            snapshot(name, of: window)
        } else {
            snapshot(name, of: NSApp.windows.first { $0.isVisible })
        }
        NSApp.terminate(nil)
    }

    /// Films for the foyer, made from clips in a folder without uploading anything.
    private static func fill(_ cinema: Cinema, from folder: URL) async {
        let clips = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { ["mp4", "mov"].contains($0.pathExtension) }
        for (i, clip) in clips.sorted(by: { $0.path > $1.path }).enumerated() {
            guard let info = try? await Encoder.inspect(clip), let poster = try? await Studio.poster(clip, at: info.duration * 0.4), let vault = try? Vault() else { continue }
            let title = clip.deletingPathExtension().lastPathComponent.replacing(#/^\d+ /#, with: "")
            let bytes = Int(info.duration * 1_450_000)
            let rendition = Rendition(file: "1080.bin", width: 1920, height: 1080, codecs: "", peak: 0, average: 0, header: Data(), pieces: [.init(offset: 0, length: bytes, duration: info.duration)])
            let details = Details(title: title, by: "", note: "", duration: info.duration, width: info.width, height: info.height, frameRate: info.frameRate, asksForNotes: true, poster: poster, captions: [], renditions: [rendition])
            let kind: Access = [.link, .password("x"), .open][i % 3]
            _ = try? cinema.library.add(Prepared(slug: "demo-\(i)", folder: folder, vault: vault, details: details), access: kind, page: URL(string: "https://films.example.com/demo-\(i)")!)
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
