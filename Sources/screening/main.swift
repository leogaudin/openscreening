import Foundation
import ScreeningKit

let help = """
Usage: screening <film> [options]

  --title <text>        Name shown on the page (default: the file name)
  --by <text>           Who made it
  --note <text>         A line under the title
  --captions <file>     A .vtt or .srt file (repeat for more languages, named like film.en.srt)
  --open                Anyone who finds the page can watch, and the title is in the address
  --password <text>     Ask for this password
                        Without either, the film opens only with the full link
  --notes               Viewers can write notes about moments and send them to you
  --4k                  Also offer 4K, when the film has it
  --download <file>     A file that viewers can save (repeat for more)
  --from-this-mac       Show the film straight from this Mac until you press Ctrl-C, without a storage
  --out <folder>        Only convert and encrypt into this folder, upload nothing

  --check               Test the storage and stop

Storage, from the environment:
  S3_ENDPOINT  S3_REGION  S3_BUCKET  S3_ACCESS_KEY  S3_SECRET_KEY  PUBLIC_URL
  S3_SESSION_TOKEN, only for temporary keys

Relay for --from-this-mac, from the environment:
  RELAY_URL, RELAY_KEY if the relay has one, and RELAY_SECRET to use the same account again (43 characters)
"""

struct Stop: Error { var text: String }

func run() async throws {
    var args = CommandLine.arguments.dropFirst()
    var film: URL?, out: URL?
    var title: String?, by = "", note = "", captions: [Captions] = [], access = Access.link, ladder = Ladder.standard, asksForNotes = false
    var downloads: [URL] = [], isFromThisMac = false
    while let a = args.popFirst() {
        func value() throws -> String {
            guard let v = args.popFirst() else { throw Stop(text: "\(a) needs a value") }
            return v
        }
        switch a {
        case "-h", "--help": return print(help)
        case "--title": title = try value()
        case "--by": by = try value()
        case "--note": note = try value()
        case "--captions": captions.append(try Captions(file: URL(filePath: try value())))
        case "--open": access = .open
        case "--password": access = .password(try value())
        case "--notes": asksForNotes = true
        case "--4k": ladder = .ultra
        case "--check":
            try await Storage(environment: ProcessInfo.processInfo.environment).check()
            return print("Viewers can reach this storage.")
        case "--download": downloads.append(URL(filePath: try value()))
        case "--from-this-mac": isFromThisMac = true
        case "--out": out = URL(filePath: try value())
        case _ where a.hasPrefix("-"): throw Stop(text: "unknown option \(a)\n\n\(help)")
        default: film = URL(filePath: a)
        }
    }
    guard let film else { throw Stop(text: help) }

    let folder = out ?? URL.temporaryDirectory.appending(path: "screening-\(UUID().uuidString)")
    defer { if out == nil { try? FileManager.default.removeItem(at: folder) } }
    let environment = ProcessInfo.processInfo.environment
    let storage = out == nil && !isFromThisMac ? try Storage(environment: environment) : nil
    let relay = isFromThisMac ? try relay(environment) : nil

    let shown = Progress()
    let began = ContinuousClock.now
    let ready = try await Studio(encoder: Encoder(ladder: ladder)).prepare(
        film, title: title ?? film.deletingPathExtension().lastPathComponent, by: by, note: note, captions: captions, asksForNotes: asksForNotes, named: access == .open, into: folder
    ) { shown.show("Converting", $0) }
    let took = (ContinuousClock.now - began) / .seconds(1)
    shown.end("Converted \(Int(ready.details.duration)) s of film in \(took.formatted(.number.precision(.fractionLength(1)))) s: "
        + "\(ready.details.renditions.count) qualities, \(ready.bytes.formatted(.byteCount(style: .file)))")

    // A library for as long as the program runs.
    let library = try Library(folder: folder.appending(path: "library"), secrets: ShortMemory())
    if let relay {
        var film = try library.host(ready, access: access, page: relay.page(ready.slug, of: try await relay.account()))
        for file in downloads { film = try await library.offer(file, with: film, on: nil) }
        // Written at once: `print` would keep it back until the end when a script is reading.
        FileHandle.standardOutput.write(Data((library.link(film).absoluteString + "\n").utf8))
        return await untilInterrupted {
            await relay.run(find: library.find, state: { state in
                if case .offline(let why) = state { FileHandle.standardError.write(Data("Offline: \(why)\n".utf8)) }
            })
        }
    }
    guard let storage else {
        let (html, fragment) = try Studio.page(ready, access: access)
        let page = folder.appending(path: "\(ready.slug).html")
        try html.write(to: page)
        let files = folder.appending(path: "\(ready.slug).files")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        for r in ready.details.renditions {
            try FileManager.default.moveItem(at: folder.appending(path: r.file), to: files.appending(path: r.file))
        }
        return print(page.lastPathComponent + (fragment.map { "#" + $0 } ?? ""))
    }
    let link = try await Studio.upload(ready, access: access, to: storage) { shown.show("Uploading", $0) }
    if !downloads.isEmpty {
        var film = try library.add(ready, access: access, page: storage.link(ready.slug))
        for file in downloads { film = try await library.offer(file, with: film, on: storage) { shown.show("Uploading \(file.lastPathComponent)", $0) } }
    }
    shown.end("Uploaded")
    print(link.absoluteString)
}

func relay(_ environment: [String: String]) throws -> Relay {
    guard let address = environment["RELAY_URL"].flatMap(URL.init(string:)) else { throw Stop(text: "Set RELAY_URL first") }
    return Relay(address: address, secret: environment["RELAY_SECRET"] ?? Relay.newSecret(), key: environment["RELAY_KEY"])
}

/// Ctrl-C ends the work instead of the program, so that everything is cleaned up.
func untilInterrupted(_ work: @escaping @Sendable () async -> Void) async {
    let task = Task { await work() }
    signal(SIGINT, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGINT)
    source.setEventHandler { task.cancel() }
    source.resume()
    await task.value
    source.cancel()
}

final class Progress: @unchecked Sendable {
    private let lock = NSLock()
    private var last = -1
    func show(_ what: String, _ share: Double) {
        lock.withLock {
            let now = Int(share * 100)
            guard now != last else { return }
            last = now
            FileHandle.standardError.write(Data("\r\u{1B}[K\(what) \(now) %".utf8))
        }
    }
    func end(_ line: String) { FileHandle.standardError.write(Data("\r\u{1B}[K\(line)\n".utf8)) }
}

do {
    try await run()
} catch {
    let text = (error as? Stop)?.text ?? error.localizedDescription
    FileHandle.standardError.write(Data("screening: \(text)\n".utf8))
    exit(1)
}
