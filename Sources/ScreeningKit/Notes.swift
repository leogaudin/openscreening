import Foundation

/// What a viewer wrote about a moment of the film. Notes travel as plain text, in any message.
public struct Note: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    /// Seconds.
    public var time: Double
    public var text: String
    public var author: String

    /// Finds the notes in a message, as the player writes them or as people type them.
    public static func parse(_ message: String) -> [Note] { (try? Engine.ask("parseNotes", ["message": message])) ?? [] }

    /// The marker list that DaVinci Resolve imports: Timelines > Import > Timeline Markers from EDL.
    public static func resolve(_ notes: [Note], title: String, rate: Double) throws -> String {
        try Engine.text("resolve", ["notes": notes, "title": title, "rate": rate])
    }

    /// For spreadsheets.
    public static func csv(_ notes: [Note], rate: Double) throws -> String { try Engine.text("csv", ["notes": notes, "rate": rate]) }
}
