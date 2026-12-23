import ScreeningKit
import SwiftUI
import UniformTypeIdentifiers

/// Everything about one film before it goes online: how it looks on the left, who may watch on the right.
struct Composer: View {
    @Bindable var cinema: Cinema
    @State private var isAddingCaptions = false

    var body: some View {
        if let current = cinema.draft {
            // Fields may still be read while the film is being closed.
            let draft = Binding(get: { cinema.draft ?? current }, set: { if cinema.draft != nil { cinema.draft = $0 } })
            HStack(alignment: .top, spacing: 34) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        poster(current)
                        HStack(spacing: 14) {
                            Text("Cover").font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.quiet)
                            Slider(value: draft.posterAt, in: 0...max(current.info.duration - 0.1, 0.1)) { editing in
                                if !editing { Task { await cinema.refreshPoster() } }
                            }
                            .tint(Palette.bulb).accessibilityLabel("Cover picture position")
                            Text(clock(current.posterAt)).font(.system(size: 12).monospacedDigit()).foregroundStyle(Palette.quiet)
                        }
                        HStack(spacing: 12) {
                            Field(name: "Title", text: draft.title)
                            Field(name: "By", text: draft.by, hint: "You or your studio")
                        }
                        Field(name: "Note", text: draft.note, hint: "Shown under the title")
                        HStack {
                            Text(facts(current)).font(.system(size: 12)).foregroundStyle(Palette.quiet)
                            Spacer()
                            if Ladder.size(width: current.info.width, height: current.info.height) > 1080 {
                                Toggle("Offer 4K", isOn: draft.isUltra).toggleStyle(.switch).controlSize(.small).font(.system(size: 13)).tint(Palette.bulb)
                            }
                        }
                    }
                    .padding(2)
                }
                .scrollIndicators(.never).scrollClipDisabled()

                VStack(alignment: .leading, spacing: 20) {
                    if cinema.relay != nil {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Where it plays from").font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.quiet)
                            Choice(options: [(.mac, "This Mac"), (.storage, "My storage")], selection: draft.place)
                            Text(current.place == .mac ? "Nothing to set up. Viewers can watch while this Mac is awake." : "Always online, in your own bucket.")
                                .font(.system(size: 12)).foregroundStyle(Palette.quiet)
                        }
                        .onChange(of: current.place) { if current.place == .mac, current.kind == .open { cinema.draft?.kind = .link } }
                    }
                    Audience(kind: draft.kind, password: draft.password, place: current.place)
                    captions(current)
                    Toggle(isOn: draft.asksForNotes) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Ask for notes").font(.system(size: 14, weight: .semibold))
                            Text("Viewers can write about any moment and send it to you.").font(.system(size: 12)).foregroundStyle(Palette.quiet)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .toggleStyle(.switch).controlSize(.small).tint(Palette.bulb)
                    Spacer(minLength: 0)
                    if current.place == .storage, cinema.storage == nil {
                        Button("Connect storage") { cinema.isSettingUp = true }.buttonStyle(Primary(large: true))
                    } else {
                        Button("Start the screening") { cinema.start() }
                            .buttonStyle(Primary(large: true)).keyboardShortcut(.defaultAction)
                            .disabled(current.title.isEmpty || !Audience.isComplete(current.kind, current.password))
                    }
                }
                .frame(width: 340)
            }
            .padding(.horizontal, 36).padding(.top, 14).padding(.bottom, 30)
            .fileImporter(isPresented: $isAddingCaptions, allowedContentTypes: [.init(filenameExtension: "srt")!, .init(filenameExtension: "vtt")!], allowsMultipleSelection: true) {
                guard case .success(let files) = $0 else { return }
                do {
                    for file in files {
                        _ = file.startAccessingSecurityScopedResource()
                        defer { file.stopAccessingSecurityScopedResource() }
                        cinema.draft?.captions.append(try Captions(file: file))
                    }
                } catch {
                    cinema.message = error.localizedDescription
                }
            }
        }
    }

    private func poster(_ current: Draft) -> some View {
        ZStack {
            Color.black
            if let poster = current.poster { Image(nsImage: poster).resizable().aspectRatio(contentMode: .fit) }
        }
        .aspectRatio(max(0.9, Double(current.info.width) / Double(max(current.info.height, 1))), contentMode: .fit)
        .frame(maxWidth: .infinity, maxHeight: 400)
        .overlay {
            Image(systemName: "play.fill").font(.system(size: 24)).foregroundStyle(.white)
                .offset(x: 2).frame(width: 74, height: 74).background(.ultraThinMaterial, in: .circle).environment(\.colorScheme, .dark)
        }
        .clipShape(.rect(cornerRadius: 14))
        .shadow(color: .black.opacity(0.35), radius: 28, y: 12)
    }

    private func facts(_ d: Draft) -> String {
        "\(clock(d.info.duration)) · \(d.info.width) × \(d.info.height) · \(Int(d.info.frameRate.rounded())) frames/s" + (d.info.hasAudio ? "" : " · no sound")
            + " · about \(d.ladder.bytes(for: d.info).fileSize)" + (d.place == .mac ? "" : " online")
    }

    private func captions(_ current: Draft) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Captions").font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.quiet)
            HStack(spacing: 8) {
                ForEach(Array(current.captions.enumerated()), id: \.offset) { index, c in
                    Button { cinema.draft?.captions.remove(at: index) } label: { Label(c.label, systemImage: "xmark") }
                        .buttonStyle(Secondary()).accessibilityLabel("Remove \(c.label) captions")
                }
                Button(current.captions.isEmpty ? "Add an SRT or VTT file" : "Add") { isAddingCaptions = true }.buttonStyle(Secondary())
            }
        }
    }
}
