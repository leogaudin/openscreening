import AppKit
import AVFoundation
import Observation
import ScreeningKit

/// A film being prepared: what the person has chosen so far.
struct Draft {
    var original: Original
    var place: Film.Place
    var title: String
    var by: String
    var note = ""
    var kind = Film.Kind.link
    var password = Draft.words()
    var posterAt: Double
    var poster: NSImage?
    var isUltra = false
    /// For a film that needs a fast connection as it is: whether it stays like that.
    var isUntouched = false
    var asksForNotes = false

    var info: FilmInfo { original.info }
    var ladder: Ladder { isUltra ? .ultra : .standard }
    var keeps: Bool { original.way == .keep || original.way == .heavy && isUntouched }
    var bytes: Int { keeps ? original.ownBytes : ladder.bytes(for: info) }

    var access: Access {
        switch kind {
        case .link: .link
        case .password: .password(password)
        case .open: .open
        }
    }

    /// Four short words: easy to say on the phone, and with 2,000 billion combinations hard to guess.
    static func words() -> String {
        (0..<4).map { _ in list.randomElement()! }.joined(separator: "-")
    }

    /// Syllables, so that no word list has to be shipped: 35 × 34 pairs give 1,190 possible words.
    private static let list: [String] = {
        let a = ["ba", "be", "bo", "da", "de", "do", "fa", "fe", "fo", "ga", "go", "ka", "ke", "ko", "la", "le", "lo", "ma", "me", "mo", "na", "ne", "no", "pa", "pe", "po", "ra", "re", "ro", "sa", "se", "so", "ta", "te", "to"]
        return a.flatMap { x in a.filter { $0 != x }.map { x + $0 } }
    }()
}

/// Versions of a film that are being made while it is shown already.
struct Growth: Equatable {
    var film: UUID
    var share = 0.0
    var began = Date()

    /// Nothing until that can be said.
    var left: TimeInterval? {
        let gone = -began.timeIntervalSinceNow
        return share > 0.003 && gone > 15 ? gone / share * (1 - share) : nil
    }
}

enum Job: Equatable {
    case converting(Double)
    case uploading(Double)
    case done(Film)
    case failed(String)
}

/// The storage as typed in. The secret key goes to the keychain, the rest to the preferences.
struct StorageForm: Codable, Equatable {
    enum Provider: String, Codable, CaseIterable, Identifiable {
        case cloudflare = "Cloudflare R2", amazon = "Amazon S3", backblaze = "Backblaze B2", other = "Other"
        var id: String { rawValue }

        var endpointHint: String {
            switch self {
            case .cloudflare: "https://<account>.r2.cloudflarestorage.com"
            case .amazon: "https://s3.eu-west-3.amazonaws.com"
            case .backblaze: "https://s3.eu-central-003.backblazeb2.com"
            case .other: "https://storage.example.com"
            }
        }

        var console: URL? {
            switch self {
            case .cloudflare: URL(string: "https://dash.cloudflare.com/?to=/:account/r2")
            case .amazon: URL(string: "https://console.aws.amazon.com/s3/")
            case .backblaze: URL(string: "https://secure.backblaze.com/b2_buckets.htm")
            case .other: nil
            }
        }

        /// The least somebody has to do there, in order.
        var steps: [String] {
            switch self {
            case .cloudflare: [
                "Create a bucket in **R2**.",
                "In its settings, add a **custom domain**. That is the public address.",
                "Create an **API token** that can read and write objects in this bucket. It shows the address and both keys.",
            ]
            case .amazon: [
                "Create a bucket in **S3** and allow everyone to **read** its objects.",
                "Its public address is **https://bucket.s3.region.amazonaws.com**.",
                "Create an **access key** for a user that may read, write and delete in this bucket only.",
            ]
            case .backblaze: [
                "Create a **public** bucket in **B2**. The bucket page shows the address.",
                "Its public address is **https://bucket.s3.region.backblazeb2.com**.",
                "Create an **application key** that can read and write this bucket only.",
            ]
            case .other: [
                "Any storage that speaks the **S3 protocol** works, for example Garage or MinIO on your own server.",
                "The bucket must be readable by everyone at an **https** address.",
            ]
            }
        }
    }

    var provider = Provider.cloudflare
    var endpoint = ""
    var region = ""
    var bucket = ""
    var accessKey = ""
    var publicBase = ""

    var isComplete: Bool { ![endpoint, bucket, accessKey, publicBase].contains("") }

    func storage(secret: String) -> Storage? {
        guard let endpoint = URL(string: endpoint), endpoint.host() != nil, let base = URL(string: publicBase), base.host() != nil else { return nil }
        // Amazon and Backblaze carry the region in the address: nobody should have to type it twice.
        let parts = endpoint.host()!.split(separator: ".")
        let guess = provider == .cloudflare ? "auto" : parts.count > 2 && parts[0] == "s3" ? String(parts[1]) : "us-east-1"
        return Storage(endpoint: endpoint, region: region.isEmpty ? guess : region, bucket: bucket, accessKey: accessKey, secretKey: secret, publicBase: base)
    }
}

@MainActor @Observable
final class Cinema {
    let library: Library
    let secrets: any Secrets
    /// The relay that comes with the app, and the one the user runs. Without either, films need a storage.
    let officialRelay: URL?
    private(set) var ownRelay: URL?
    let isFromAppStore: Bool
    private(set) var relay: Relay?
    private(set) var films: [Film] = []
    var draft: Draft?
    var job: Job?
    var form = StorageForm()
    var sheet: Sheet?
    var message: String?
    private var work: Task<Void, Never>?
    /// Converted but not fully uploaded yet.
    private var converted: Prepared?
    private var posters: [UUID: NSImage] = [:]
    private(set) var growth: Growth?
    private var growing: Task<Void, Never>?
    private var making: (film: UUID, work: Task<[Rendition], any Error>)?

    // Films shown from this Mac.
    var account: RelayAccount?
    /// Runs while the user pays in the browser.
    var payment: Task<Void, Never>?
    var relayState = Relay.State.connecting
    var showing: [Task<Void, Never>] = []
    var watched: [String: Date] = [:]
    /// The name of a film that is being opened. A big MKV takes a while.
    var opening: String?

    enum Sheet: String, Identifiable {
        case storage, credit, relay, account
        var id: Self { self }
    }

    private let settings: UserDefaults

    init(folder: URL, secrets: any Secrets, settings: UserDefaults = .standard, officialRelay: URL?, ownRelay: URL?, isFromAppStore: Bool) throws {
        (self.secrets, self.settings, self.officialRelay, self.ownRelay, self.isFromAppStore) = (secrets, settings, officialRelay, ownRelay, isFromAppStore)
        relay = if let ownRelay { try Self.relay(at: ownRelay, key: Self.ownRelayKey(in: secrets), in: secrets) } else { try officialRelay.map { try Self.relay(at: $0, key: nil, in: secrets) } }
        library = try Library(folder: folder, secrets: secrets)
        films = library.films
        if let data = settings.data(forKey: "storage"), let saved = try? JSONDecoder().decode(StorageForm.self, from: data) { form = saved }
    }

    var storage: Storage? {
        guard form.isComplete, let secret = secrets.load("storage") else { return nil }
        return form.storage(secret: String(decoding: secret, as: UTF8.self))
    }

    var isWorking: Bool {
        switch job {
        case .converting, .uploading: true
        default: false
        }
    }

    func reload() {
        films = library.films
        keepShowing()
    }

    // MARK: A new film

    func open(_ url: URL) async {
        guard !isWorking, opening == nil else { return }
        opening = url.deletingPathExtension().lastPathComponent
        defer { opening = nil }
        _ = url.startAccessingSecurityScopedResource()
        do {
            let original = try await Original(url, helper: Self.workFolder())
            let name = url.deletingPathExtension().lastPathComponent.replacing("_", with: " ")
            let cover = await Studio.goodCover(original.film, duration: original.info.duration)
            job = nil
            draft?.original.close()
            let place = relay == nil ? .storage : settings.string(forKey: "place").flatMap(Film.Place.init) ?? .mac
            draft = Draft(original: original, place: place, title: name, by: settings.string(forKey: "by") ?? "", posterAt: cover)
            await refreshPoster()
        } catch {
            message = error.localizedDescription
        }
    }

    func refreshPoster() async {
        guard let draft, let data = try? await Studio.poster(draft.original.film, at: draft.posterAt), self.draft?.original.film == draft.original.film else { return }
        self.draft?.poster = NSImage(data: data)
    }

    func start() {
        guard let draft, !isWorking else { return }
        settings.set(draft.by, forKey: "by")
        settings.set(draft.place.rawValue, forKey: "place")
        forgetConverted()
        job = .converting(0)
        let folder = Self.workFolder()
        work = Task {
            let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Converting and uploading a film")
            defer { ProcessInfo.processInfo.endActivity(awake) }
            do {
                try Self.checkRoom(for: draft)
                let ready = try await Studio(encoder: Encoder(ladder: draft.ladder)).prepare(
                    draft.original, title: draft.title, by: draft.by, note: draft.note, posterAt: draft.posterAt,
                    asksForNotes: draft.asksForNotes, named: draft.kind == .open, keeps: draft.keeps, into: folder
                ) { share in Task { @MainActor in if case .converting = self.job { self.job = .converting(share) } } }
                converted = ready
                try await deliver(ready, draft)
            } catch {
                stopped(by: error)
            }
            if converted == nil { try? FileManager.default.removeItem(at: folder) }
        }
    }

    /// After a failure. A film that was already converted only has to be uploaded.
    func retry() {
        guard let converted, let draft else {
            job = nil
            return start()
        }
        job = .uploading(0)
        work = Task {
            let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Uploading a film")
            defer { ProcessInfo.processInfo.endActivity(awake) }
            do { try await deliver(converted, draft) } catch { stopped(by: error) }
        }
    }

    /// The last step: onto this Mac's shelf, or into the storage.
    private func deliver(_ ready: Prepared, _ draft: Draft) async throws {
        let film: Film
        if draft.place == .mac, let relay {
            film = try library.host(ready, access: draft.access, page: relay.page(ready.slug, of: try await signIn(to: relay)))
        } else {
            guard let storage else { throw LibraryError.noStorage }
            job = .uploading(0)
            try await Studio.upload(ready, access: draft.access, to: storage) { share in
                Task { @MainActor in if case .uploading = self.job { self.job = .uploading(share) } }
            }
            film = try library.add(ready, access: draft.access, page: storage.link(ready.slug))
        }
        if ready.details.growing {
            try library.promise(film, original: (try? draft.original.file.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess])) ?? Data())
        }
        forgetConverted()
        job = .done(film)
        reload()
        keepGrowing()
    }

    // MARK: More versions of a film that is shown already

    /// Makes the versions that films still lack, one film after the other, also those from before the app was closed.
    func keepGrowing() {
        guard growing == nil else { return }
        growing = Task {
            defer { growing = nil }
            var tried: [UUID: Int] = [:]
            while let film = library.promised.first(where: { tried[$0.id, default: 0] < 2 }) {
                tried[film.id, default: 0] += 1
                let isLast = tried[film.id] == 2
                do { try await grow(film) } catch where isLast && !(error is Missing) {
                    // It stays as it is, and the next start would fail too.
                    try? await library.grow(film, [], from: .temporaryDirectory, on: storage)
                } catch {
                    // The encoder gives up now and then while the Mac is short of memory.
                    try? await Task.sleep(for: .seconds(20))
                }
                growth = nil
                reload()
            }
        }
    }

    /// The original is gone, perhaps with its disk.
    private struct Missing: Error {}

    private func grow(_ film: Film) async throws {
        guard let claim = library.claim(film) else { return }
        var isOld = false
        guard film.place == .mac || storage != nil, let file = try? URL(resolvingBookmarkData: claim.original, options: [.withSecurityScope, .withoutUI, .withoutMounting], bookmarkDataIsStale: &isOld),
              file.startAccessingSecurityScopedResource() else { throw Missing() }
        defer { file.stopAccessingSecurityScopedResource() }
        guard FileManager.default.isReadableFile(atPath: file.path) else { throw Missing() }
        let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Making versions of a film for other devices"), folder = Self.workFolder()
        defer {
            ProcessInfo.processInfo.endActivity(awake)
            try? FileManager.default.removeItem(at: folder)
        }
        growth = Growth(film: film.id)
        let original = try await Original(file, helper: Self.workFolder())
        defer { original.close() }
        let work = Task {
            try await Studio().grow(original, claim, into: folder) { share in Task { @MainActor in if self.growth?.film == film.id { self.growth?.share = share } } }
        }
        making = (film.id, work)
        defer { making = nil }
        let more = try await work.value
        try await library.grow(film, more, from: folder, on: storage)
    }

    private func stopped(by error: Error) {
        let isCancelled = error is CancellationError || Task.isCancelled
        if isCancelled { forgetConverted() }
        job = isCancelled ? nil : .failed(error.localizedDescription)
    }

    private func forgetConverted() {
        if let converted { try? FileManager.default.removeItem(at: converted.folder) }
        converted = nil
    }

    // MARK: Room on this Mac

    struct NoRoom: LocalizedError {
        var needed: Int
        var errorDescription: String? { "Preparing this film needs \(needed.formatted(.byteCount(style: .file))) of free space on this Mac." }
    }

    private static let workPrefix = "screening-"
    private static func workFolder() -> URL { URL.temporaryDirectory.appending(path: workPrefix + UUID().uuidString) }

    static func checkRoom(for draft: Draft) throws {
        // A little more than the estimate, and enough left for the Mac itself.
        let needed = draft.bytes * 5 / 4 + 2_000_000_000
        let free = try URL.temporaryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? .max
        if free < needed { throw NoRoom(needed: needed) }
    }

    /// Converted films left behind when the app was closed halfway.
    static func clearLeftovers() {
        let folder = URL.temporaryDirectory
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(workPrefix) {
            try? FileManager.default.removeItem(at: folder.appending(path: name))
        }
    }

    func cancel() { work?.cancel() }

    func close() {
        forgetConverted()
        draft?.original.close()
        draft = nil
        job = nil
    }

    // MARK: Films that are online

    func poster(_ film: Film) -> NSImage? {
        if let known = posters[film.id] { return known }
        let image = library.poster(film).flatMap(NSImage.init(data:))
        posters[film.id] = image
        return image
    }

    func copyLink(_ film: Film) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(library.link(film).absoluteString, forType: .string)
    }

    /// Clipboard managers leave this out of their history.
    func copySecret(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        NSPasteboard.general.setString("", forType: .init("org.nspasteboard.ConcealedType"))
    }

    func embedCode(_ film: Film) -> String {
        "<iframe src=\"\(library.link(film).absoluteString)\" style=\"width:100%;aspect-ratio:16/9;border:0\" allow=\"fullscreen; picture-in-picture\" allowfullscreen></iframe>"
    }

    func change(_ film: Film, access: Access) async throws {
        _ = try await library.change(film, access: access, on: storage)
        reload()
    }

    func offer(_ file: URL, with film: Film, progress: @escaping @Sendable (Double) -> Void) async throws {
        _ = file.startAccessingSecurityScopedResource()
        defer { file.stopAccessingSecurityScopedResource() }
        _ = try await library.offer(file, with: film, on: storage, progress: progress)
        reload()
    }

    func withdraw(_ download: Download, from film: Film) async throws {
        _ = try await library.withdraw(download, from: film, on: storage)
        reload()
    }

    func remove(_ film: Film) async {
        do {
            try await library.remove(film, from: storage)
            if making?.film == film.id { making?.work.cancel() }
            reload()
        } catch LibraryError.noStorage {
            sheet = .storage
        } catch {
            message = error.localizedDescription
        }
    }

    // MARK: Storage

    /// Saves the storage only when a test upload can be read back.
    func connect(_ new: StorageForm, secret: String) async throws {
        guard let storage = new.storage(secret: secret) else { throw URLError(.badURL) }
        try await storage.check()
        try secrets.save(Data(secret.utf8), for: "storage")
        form = new
        settings.set(try JSONEncoder().encode(new), forKey: "storage")
        sheet = nil
    }

    // MARK: Relay

    /// Moves the films on this Mac to a relay of the user. Nothing changes when it can't be reached.
    func connect(relay text: String, key: String) async throws {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines), full = text.contains("://") ? text : "https://" + text
        guard let address = URL(string: full), let host = address.host(), address.scheme == "https" || host == "localhost" else { throw URLError(.badURL) }
        let new = try Self.relay(at: address, key: key, in: secrets), account = try await new.account()
        try secrets.save(Data(key.utf8), for: "relay key")
        settings.set(address.absoluteString, forKey: "relay")
        try use(new, account)
        ownRelay = address
    }

    func leaveOwnRelay() async throws {
        let official = try officialRelay.map { try Self.relay(at: $0, key: nil, in: secrets) }
        try use(official, try await official?.account())
        ownRelay = nil
        settings.removeObject(forKey: "relay")
        secrets.remove("relay key")
    }

    struct BadKey: LocalizedError {
        var errorDescription: String? { "This is not a complete key. It has 43 letters and digits." }
    }

    /// Opens this Mac's account. Another Mac that has it uses the same credit.
    var accountKey: String? { relay.flatMap { secrets.load(Self.account(at: $0.address)) }.map { String(decoding: $0, as: UTF8.self) } }

    /// Uses the account of another Mac. Nothing changes when the relay can't be reached.
    func useAccount(key text: String) async throws {
        let secret = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let relay, Relay.isSecret(secret) else { throw BadKey() }
        let new = Relay(address: relay.address, secret: secret, key: ownRelay == nil ? nil : ownRelayKey), account = try await new.account()
        try secrets.save(Data(secret.utf8), for: Self.account(at: relay.address))
        try use(new, account)
    }

    /// Deletes this Mac's account. The next film that is shown from here gets a new one.
    func deleteAccount() async throws {
        guard let relay, shown.isEmpty else { return }
        try await relay.deleteAccount()
        secrets.remove(Self.account(at: relay.address))
        try use(Self.relay(at: relay.address, key: ownRelay == nil ? nil : ownRelayKey, in: secrets), nil)
    }

    private func use(_ new: Relay?, _ account: RelayAccount?) throws {
        if let new, let account { try library.move(to: new.base(of: account)) }
        stopShowing()
        payment?.cancel()
        (relay, self.account, sheet, payment) = (new, account, nil, nil)
        reload()
    }
}
