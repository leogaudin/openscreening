@preconcurrency import AVFoundation
import Foundation

/// A sound that viewers can choose, and the film's tracks that are heard together in it.
public struct Mix: Codable, Sendable, Equatable {
    public var label: String
    public var language: String
    public var tracks: [Int]
}

/// What a film brings along besides its picture. The names and the rules are the engine's, see engine/src/tracks.rs.
extension Encoder {
    private struct Track: Encodable {
        var language: String, title: String, isOn: Bool, isForced: Bool, isForDeaf: Bool
    }

    private struct Cue: Encodable {
        var start: Double, end: Double, text: String
    }

    public static func sounds(of film: URL) async throws -> [Mix] { try await sounds(in: AVURLAsset(url: film)) }

    static func sounds(in asset: AVAsset) async throws -> [Mix] {
        var tracks: [Track] = []
        for track in try await asset.loadTracks(withMediaType: .audio) { tracks.append(try await about(track)) }
        return try Engine.ask("mixes", ["tracks": tracks])
    }

    private static func about(_ track: AVAssetTrack, isForced: Bool = false, isForDeaf: Bool = false) async throws -> Track {
        let (tag, code, isOn, about) = try await track.load(.extendedLanguageTag, .languageCode, .isEnabled, .metadata)
        let names = [AVMetadataIdentifier.commonIdentifierTitle, .quickTimeUserDataTrackName]
        var title = ""
        for name in names where title.isEmpty {
            title = try await AVMetadataItem.metadataItems(from: about, filteredByIdentifier: name).first?.load(.stringValue) ?? ""
        }
        return Track(language: tag ?? code ?? "", title: title, isOn: isOn, isForced: isForced, isForDeaf: isForDeaf)
    }

    /// The captions inside a film. Those that are pictures, as on discs, stay out.
    public static func captions(of film: URL) async -> [Captions] {
        struct Found: Encodable { var track: Track, cues: [Cue] }
        let asset = AVURLAsset(url: film)
        func marked(_ mark: AVMediaCharacteristic) async -> [CMPersistentTrackID] { (try? await asset.loadTracks(withMediaCharacteristic: mark).map(\.trackID)) ?? [] }
        let (forced, deaf) = (await marked(.containsOnlyForcedSubtitles), await marked(.transcribesSpokenDialogForAccessibility))
        var found: [Found] = []
        for track in (try? await asset.loadTracks(withMediaType: .subtitle)) ?? [] {
            guard let about = try? await about(track, isForced: forced.contains(track.trackID), isForDeaf: deaf.contains(track.trackID)), let cues = try? cues(of: track, in: asset) else { continue }
            found.append(Found(track: about, cues: cues))
        }
        return (try? Engine.ask("subtitles", ["tracks": found])) ?? []
    }

    /// Each sample is the length of its text in two bytes, the text, and its style, which stays out.
    private static func cues(of track: AVAssetTrack, in asset: AVAsset) throws -> [Cue] {
        let reader = try AVAssetReader(asset: asset), output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { return [] }
        reader.add(output)
        guard reader.startReading() else { return [] }
        var cues: [Cue] = []
        while let some = output.copyNextSampleBuffer() {
            for sample in (try? some.singleSampleBuffers()).map(Array.init) ?? [some] {
                guard let data = try? sample.dataBuffer?.dataBytes(), data.count > 2 else { continue }
                let text = data.dropFirst(2).prefix(Int(data[0]) << 8 | Int(data[1])), start = sample.presentationTimeStamp.seconds
                let words = text.starts(with: [0xFE, 0xFF]) ? String(data: text, encoding: .utf16) : String(decoding: text, as: UTF8.self)
                if let words, !words.isEmpty, start.isFinite, sample.duration.isNumeric { cues.append(Cue(start: start, end: start + sample.duration.seconds, text: words)) }
            }
        }
        return cues
    }

    static func chapters(of film: URL) async -> [Chapter] {
        let asset = AVURLAsset(url: film)
        // Many films don't say which language their chapters are in, and then none matches.
        guard let duration = try? await asset.load(.duration).seconds, let languages = try? await asset.load(.availableChapterLocales),
              let language = languages.first(where: { $0.language.languageCode == Locale.current.language.languageCode }) ?? languages.first,
              let groups = try? await asset.loadChapterMetadataGroups(withTitleLocale: language, containingItemsWithCommonKeys: []) else { return [] }
        var found: [Chapter] = []
        for group in groups {
            let title = try? await AVMetadataItem.metadataItems(from: group.items, filteredByIdentifier: .commonIdentifierTitle).first?.load(.stringValue)
            found.append(Chapter(time: group.timeRange.start.seconds, title: title ?? ""))
        }
        return (try? Engine.ask("chapters", ["chapters": found, "duration": duration])) ?? []
    }
}
