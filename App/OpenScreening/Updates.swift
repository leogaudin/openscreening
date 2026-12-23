import Foundation
import Observation
import ScreeningKit

/// The version from the website asks once a day whether there is a newer one. For the other, the App Store does this.
@MainActor @Observable final class Updates {
    private struct Latest: Decodable { var version: String }

    let site: URL?
    private(set) var newer: String?

    init(site: URL?) { self.site = site }

    static func standard() -> Updates {
        #if DEBUG
        if let site = UserDefaults.standard.url(forKey: "debugSite") { return Updates(site: site) }
        #endif
        let address = Bundle.main.object(forInfoDictionaryKey: "OpenScreeningSite") as? String
        return Updates(site: address.flatMap { $0.isEmpty ? nil : URL(string: $0) })
    }

    /// Asks for the same small file as everybody, and says nothing about this Mac.
    func watch(from current: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0", every pause: Duration = .seconds(86_400)) async {
        guard let site else { return }
        let session = URLSession(configuration: .ephemeral)
        while !Task.isCancelled {
            if let (data, _) = try? await session.data(from: site.appending(path: "version.json")), let latest = try? JSONDecoder().decode(Latest.self, from: data) {
                newer = Version.isNewer(latest.version, than: current) ? latest.version : nil
            }
            try? await Task.sleep(for: pause)
        }
    }
}
