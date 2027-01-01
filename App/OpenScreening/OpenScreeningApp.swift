import ScreeningKit
import SwiftUI

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    var cinema: Cinema? { didSet { openWaiting() } }
    private var waiting: URL?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(sheetOpens), name: NSWindow.willBeginSheetNotification, object: nil)
        #if DEBUG
        if Debug.isUnseen { cinema = Debug.runUnseen() }
        #endif
    }

    /// From the Finder. When that starts the app, the film arrives before the window.
    func application(_ application: NSApplication, open urls: [URL]) {
        waiting = urls.first
        openWaiting()
    }

    private func openWaiting() {
        guard let cinema, let film = waiting else { return }
        waiting = nil
        Task { await cinema.open(film) }
    }

    @objc private func wake() { cinema?.wake() }

    /// An open sheet normally keeps an app from quitting, and the Mac from shutting down. None of ours holds anything to lose.
    @objc private func sheetOpens(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        Task { window.sheets.forEach { $0.preventsApplicationTerminationWhenModal = false } }
    }

    /// Films shown from this Mac go on without a window: the menu bar has the app then.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { cinema?.isWorking != true && cinema?.shown.isEmpty != false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let cinema, cinema.isWorking || !cinema.shown.isEmpty else { return .terminateNow }
        let alert = NSAlert(), count = cinema.shown.count
        alert.messageText = cinema.isWorking ? "Quit while the film is on its way?" : count == 1 ? "Stop showing “\(cinema.shown[0].title)”?" : "Stop showing \(count) films?"
        alert.informativeText = cinema.isWorking ? "The film is not online yet, and would have to start again." : "Viewers can watch again when you open the app the next time."
        alert.addButton(withTitle: "Keep Going")
        alert.addButton(withTitle: "Quit")
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn ? .terminateCancel : .terminateNow
    }
}

@main
struct OpenScreeningApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var opened = Result { try Cinema.standard() }
    @AppStorage("appearance") private var appearance = ""

    var body: some Scene {
        Window("OpenScreening", id: "main") {
            Group {
                switch opened {
                case .success(let cinema):
                    ContentView(cinema: cinema).onAppear { appeared(cinema) }
                        .task { cinema.keepShowing(); cinema.keepGrowing(); await cinema.redeemOpenPurchases() }
                case .failure(let error):
                    ContentUnavailableView("The library could not be read", systemImage: "film", description: Text(error.localizedDescription))
                }
            }
            .frame(minWidth: 900, minHeight: 620)
            .preferredColorScheme(appearance == "dark" ? .dark : appearance == "light" ? .light : nil)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1120, height: 740)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .help) {
                Button("Licences") { Bundle.main.url(forResource: "LICENCES", withExtension: "txt").map { _ = NSWorkspace.shared.open($0) } }
            }
        }

        MenuBarExtra(isInserted: .constant(!shown.isEmpty)) {
            if case .success(let cinema) = opened { ShowingMenu(cinema: cinema) }
        } label: {
            Image(systemName: "film").accessibilityLabel("OpenScreening")
        }
    }

    private func appeared(_ cinema: Cinema) {
        #if DEBUG
        if Debug.isUnseen { return }
        #endif
        delegate.cinema = cinema
    }

    private var shown: [Film] { (try? opened.get().shown) ?? [] }
}

/// The app's place in the menu bar while films are shown from this Mac.
struct ShowingMenu: View {
    @Bindable var cinema: Cinema
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text(cinema.relayState.isOnline ? "Showing \(cinema.shown.count == 1 ? "1 film" : "\(cinema.shown.count) films")" : "Offline. Trying again…")
        if let left = cinema.account?.left { Text("\(left.credit) of credit left") }
        Divider()
        ForEach(cinema.shown.prefix(8)) { film in Button("Copy Link to “\(film.title)”") { cinema.copyLink(film) } }
        Divider()
        Toggle("Open at Login", isOn: $cinema.opensAtLogin)
        Button("Open OpenScreening") { openWindow(id: "main"); NSApp.activate() }
        Button("Quit") { NSApp.terminate(nil) }
    }
}

extension Cinema {
    static func standard() throws -> Cinema {
        #if DEBUG
        if let debug = try Debug.cinema() { return debug }
        #endif
        clearLeftovers()
        return try Cinema(folder: .applicationSupportDirectory.appending(path: "Library"), secrets: Keychain(service: "org.leogaudin.openscreening"),
                          officialRelay: (Bundle.main.object(forInfoDictionaryKey: "OpenScreeningRelay") as? String).flatMap(URL.init(string:)),
                          ownRelay: UserDefaults.standard.string(forKey: "relay").flatMap(URL.init(string:)),
                          isFromAppStore: Bundle.main.object(forInfoDictionaryKey: "OpenScreeningShop") as? String == "apple")
    }
}
