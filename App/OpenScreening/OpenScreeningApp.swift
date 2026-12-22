import ScreeningKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    var cinema: Cinema?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { cinema?.isWorking != true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard cinema?.isWorking == true else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Quit while the film is on its way?"
        alert.informativeText = "The film is not online yet, and would have to start again."
        alert.addButton(withTitle: "Keep Going")
        alert.addButton(withTitle: "Quit")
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
                case .success(let cinema): ContentView(cinema: cinema).onAppear { delegate.cinema = cinema }
                case .failure(let error):
                    ContentUnavailableView("The library could not be read", systemImage: "film", description: Text(error.localizedDescription))
                }
            }
            .frame(minWidth: 900, minHeight: 620)
            .preferredColorScheme(appearance == "dark" ? .dark : appearance == "light" ? .light : nil)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1120, height: 740)
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}

extension Cinema {
    static func standard() throws -> Cinema {
        #if DEBUG
        if let debug = try Debug.cinema() { return debug }
        #endif
        clearLeftovers()
        return try Cinema(folder: .applicationSupportDirectory.appending(path: "Library"), secrets: Keychain(service: "org.leogaudin.openscreening"))
    }
}
