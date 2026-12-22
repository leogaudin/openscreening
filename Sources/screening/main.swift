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
  --out <folder>        Only convert and encrypt into this folder, upload nothing

  --check               Test the storage and stop

Storage, from the environment:
  S3_ENDPOINT  S3_REGION  S3_BUCKET  S3_ACCESS_KEY  S3_SECRET_KEY  PUBLIC_URL
  S3_SESSION_TOKEN, only for temporary keys
"""

struct Stop: Error { var text: String }

func run() async throws {
    var args = CommandLine.arguments.dropFirst()
    var film: URL?, out: URL?
    var title: String?, by = "", note = "", captions: [Captions] = [], access = Access.link, ladder = Ladder.standard, asksForNotes = false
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
        case "--out": out = URL(filePath: try value())
        case _ where a.hasPrefix("-"): throw Stop(text: "unknown option \(a)\n\n\(help)")
        default: film = URL(filePath: a)
        }
    }
    guard let film else { throw Stop(text: help) }

    let folder = out ?? URL.temporaryDirectory.appending(path: "screening-\(UUID().uuidString)")
    defer { if out == nil { try? FileManager.default.removeItem(at: folder) } }
    let storage = out == nil ? try Storage(environment: ProcessInfo.processInfo.environment) : nil

    let shown = Progress()
    let began = ContinuousClock.now
    let ready = try await Studio(encoder: Encoder(ladder: ladder)).prepare(
        film, title: title ?? film.deletingPathExtension().lastPathComponent, by: by, note: note, captions: captions, asksForNotes: asksForNotes, named: access == .open, into: folder
    ) { shown.show("Converting", $0) }
    let took = (ContinuousClock.now - began) / .seconds(1)
    shown.end("Converted \(Int(ready.details.duration)) s of film in \(took.formatted(.number.precision(.fractionLength(1)))) s: "
        + "\(ready.details.renditions.count) qualities, \(ready.bytes.formatted(.byteCount(style: .file)))")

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
    shown.end("Uploaded")
    print(link.absoluteString)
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
