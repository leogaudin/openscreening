import Foundation

public enum CaptionsError: LocalizedError {
    case unreadable

    public var errorDescription: String? { "This is not an SRT or WebVTT file." }
}

extension Captions {
    /// Reads .vtt or .srt. `film.fr.srt` gives French; without a language in the name it is English.
    public init(file: URL) throws {
        let text = try String(contentsOf: file, encoding: .utf8)
        let code = file.deletingPathExtension().pathExtension
        let known = code.isEmpty ? nil : Locale(identifier: code).localizedString(forLanguageCode: code)
        self.init(label: known?.localizedCapitalized ?? "English", language: known == nil ? "en" : code, vtt: try Self.webVTT(text))
    }

    static func webVTT(_ text: String) throws -> String {
        let text = text.replacing("\u{FEFF}", with: "").replacing("\r\n", with: "\n").replacing("\r", with: "\n")
        if text.hasPrefix("WEBVTT") { return text }
        guard text.contains("-->") else { throw CaptionsError.unreadable }
        // SRT differs in the header and in the comma before the milliseconds.
        return "WEBVTT\n\n" + text.replacing(/(\d\d:\d\d:\d\d),(\d\d\d)/) { "\($0.1).\($0.2)" }
    }
}
