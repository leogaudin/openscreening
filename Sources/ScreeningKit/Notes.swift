import Foundation

/// What a viewer wrote about a moment of the film. Notes travel as plain text, in any message.
public struct Note: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    /// Seconds.
    public var time: Double
    public var text: String
    public var author: String

    public init(id: UUID = UUID(), time: Double, text: String, author: String = "") {
        (self.id, self.time, self.text, self.author) = (id, time, text, author)
    }

    /// Finds the notes in a message: lines that start with a time, as the player writes them or as people type them.
    /// A line without a time continues the note above it, and `— Name` signs the notes before it.
    public static func parse(_ message: String) -> [Note] {
        let timed = /^(?:(\d+):)?(\d{1,2}):(\d{2}(?:[.,]\d+)?)\s*[-–—:]?\s+(\S.*)$/
        let signature = /^(?:—|–|--)\s*(\S.*)$/
        var notes: [Note] = [], unsigned = 0
        for line in message.components(separatedBy: .newlines) {
            // Mail programs put quote marks in front, people put bullets.
            let line = String(line.trimmingCharacters(in: .whitespaces).trimmingPrefix(/(?:[>*•]\s*|-\s+)+/))
            if let m = line.wholeMatch(of: timed), let minutes = Double(m.2), let seconds = Double(m.3.replacing(",", with: ".")), seconds < 60 {
                let hours = m.1.flatMap { Double($0) } ?? 0
                notes.append(Note(time: hours * 3600 + minutes * 60 + seconds, text: String(m.4)))
            } else if let m = line.wholeMatch(of: signature) {
                for i in unsigned..<notes.count { notes[i].author = String(m.1) }
                unsigned = notes.count
            } else if !line.isEmpty, notes.count > unsigned {
                notes[notes.count - 1].text += " " + line
            }
        }
        return notes
    }

    // MARK: For editing apps

    /// `01:00:14:07` for a timeline that starts at one hour, as they usually do. Counts without dropped frames.
    static func timecode(_ time: Double, rate: Double, start: Int) -> String {
        let base = max(1, Int(rate.rounded())), frame = Int((time * rate).rounded()) + start * 3600 * base
        return [frame / base / 3600, frame / base / 60 % 60, frame / base % 60, frame % base].map { String(format: "%02d", $0) }.joined(separator: ":")
    }

    /// The marker list that DaVinci Resolve imports: Timelines > Import > Timeline Markers from EDL.
    public static func resolve(_ notes: [Note], title: String, rate: Double, start: Int = 1) -> String {
        var out = "TITLE: \(title.components(separatedBy: .newlines).joined(separator: " "))\nFCM: NON-DROP FRAME\n"
        for (i, note) in notes.sorted(by: { $0.time < $1.time }).enumerated() {
            let from = timecode(note.time, rate: rate, start: start), to = timecode(note.time + 1 / rate, rate: rate, start: start)
            let text = [note.author, note.text].filter { !$0.isEmpty }.joined(separator: ": ").replacing("|", with: "/")
            out += "\n\(String(format: "%03d", i + 1))  001      V     C        \(from) \(to) \(from) \(to)  \n |C:ResolveColorYellow |M:\(text) |D:1\n"
        }
        return out.replacing("\n", with: "\r\n")  // As Resolve writes them.
    }

    /// For spreadsheets.
    public static func csv(_ notes: [Note], rate: Double, start: Int = 1) -> String {
        let cell = { (s: String) in
            // A leading = + - @ would run as a formula in a spreadsheet, and notes come from outside.
            let safe = s.first.map { "=+-@\t".contains($0) } == true ? "'" + s : s
            return "\"" + safe.replacing("\"", with: "\"\"") + "\""
        }
        return (["Timecode,Seconds,Note,From"] + notes.sorted { $0.time < $1.time }.map {
            [timecode($0.time, rate: rate, start: start), String(format: "%.2f", $0.time), cell($0.text), cell($0.author)].joined(separator: ",")
        }).joined(separator: "\n") + "\n"
    }
}
