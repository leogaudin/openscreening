import ScreeningKit
import SwiftUI
import UniformTypeIdentifiers

/// Notes that viewers sent back, by any message, on their way to the editing app.
struct NotesSheet: View {
    let library: Library
    let film: Film
    @State private var notes: [Note]
    @State private var trouble: String?
    @State private var export: Export?
    @Environment(\.dismiss) private var dismiss

    private struct Export {
        var file: TextFile
        var type: UTType
        var name: String
    }

    init(library: Library, film: Film) {
        (self.library, self.film) = (library, film)
        _notes = State(initialValue: library.notes(film).sorted { $0.time < $1.time })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .firstTextBaseline) {
                Text("Notes from viewers").font(.system(size: 26, weight: .bold)).tracking(-0.6)
                Text(film.title).foregroundStyle(Palette.quiet).lineLimit(1)
                Spacer()
                Button("Paste notes", action: paste).buttonStyle(Primary()).keyboardShortcut("v")
            }
            if notes.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "text.bubble").font(.system(size: 30)).foregroundStyle(Palette.bulbText)
                    Text("Copy the message with the notes, then paste it here.").foregroundStyle(Palette.quiet)
                    Text("Any text with times works, such as “1:24 shorter”.").font(.system(size: 12)).foregroundStyle(Palette.quiet)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(notes) { note in
                            HStack(alignment: .firstTextBaseline, spacing: 14) {
                                Text(clock(note.time)).font(.system(size: 13, weight: .semibold).monospacedDigit()).foregroundStyle(Palette.bulbText).frame(width: 52, alignment: .leading)
                                Text(note.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                Text(note.author).font(.system(size: 12)).foregroundStyle(Palette.quiet)
                                Button { keep(notes.filter { $0.id != note.id }) } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)) }
                                    .buttonStyle(.plain).foregroundStyle(Palette.quiet).accessibilityLabel("Remove the note at \(clock(note.time))")
                            }
                            .padding(.vertical, 11)
                            Divider().overlay(Palette.hairline)
                        }
                    }
                }
            }
            if let trouble { Text(trouble).font(.system(size: 13)).foregroundStyle(Palette.bad) }
            HStack(spacing: 10) {
                Button("Save markers for DaVinci Resolve") {
                    save(as: UTType(filenameExtension: "edl") ?? .plainText) { try Note.resolve(notes, title: film.title, rate: $0) }
                }
                Button("Save as spreadsheet") {
                    save(as: .commaSeparatedText) { try Note.csv(notes, rate: $0) }
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .buttonStyle(Secondary())
        }
        .padding(28).frame(width: 640, height: 480).background(Palette.wall).foregroundStyle(Palette.ink)
        .fileExporter(isPresented: Binding(get: { export != nil }, set: { if !$0 { export = nil } }), document: export?.file,
                      contentType: export?.type ?? .plainText, defaultFilename: export?.name) {
            if case .failure(let error) = $0 { trouble = error.localizedDescription }
        }
    }

    private func save(as type: UTType, _ write: (_ rate: Double) throws -> String) {
        do { export = Export(file: TextFile(text: try write(library.frameRate(film))), type: type, name: film.title + " notes") } catch { trouble = error.localizedDescription }
    }

    private func paste() {
        let found = Note.parse(NSPasteboard.general.string(forType: .string) ?? "")
        // Pasting the same message twice must not double the notes.
        let new = found.filter { note in !notes.contains { $0.time == note.time && $0.text == note.text && $0.author == note.author } }
        trouble = found.isEmpty ? "The text you copied has no times in it, such as 1:24." : new.isEmpty ? "These notes are already here." : nil
        if !new.isEmpty { keep((notes + new).sorted { $0.time < $1.time }) }
    }

    private func keep(_ new: [Note]) {
        do {
            try library.save(new, for: film)
            notes = new
        } catch {
            trouble = error.localizedDescription
        }
    }
}

struct TextFile: FileDocument {
    static let readableContentTypes = [UTType.plainText]
    static let writableContentTypes = [UTType(filenameExtension: "edl") ?? .plainText, .commaSeparatedText, .plainText]
    var text: String

    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws { text = String(decoding: configuration.file.regularFileContents ?? Data(), as: UTF8.self) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: Data(text.utf8)) }
}
