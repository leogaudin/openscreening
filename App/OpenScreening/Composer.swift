import AVKit
import ScreeningKit
import SwiftUI
import UniformTypeIdentifiers

/// Everything about one film before it goes online: how it looks on the left, who may watch on the right.
struct Composer: View {
    @Bindable var cinema: Cinema
    @State private var isAddingCaptions = false
    @State private var player: AVPlayer?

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
                            if current.info.size > 1080, !current.keeps {
                                Toggle("Also in 4K", isOn: draft.isUltra).toggleStyle(.switch).controlSize(.small).font(.system(size: 13)).tint(Palette.bulb)
                            }
                        }
                    }
                    .padding(2)
                }
                .scrollIndicators(.never).scrollClipDisabled()

                VStack(alignment: .leading, spacing: 20) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            if cinema.relay != nil {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("Where it plays from").font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.quiet)
                                    Choice(options: [(.mac, "This Mac"), (.storage, "My storage")], selection: draft.place)
                                    Text(current.place == .mac ? "Nothing to set up. Viewers can watch while this Mac is awake." : "Always online, in your own bucket.")
                                        .font(.system(size: 12)).foregroundStyle(Palette.quiet)
                                }
                            }
                            Audience(kind: draft.kind, password: draft.password, place: current.place)
                            if current.original.sounds.count > 1 {
                                tracks("Sound", current.original.sounds.map(\.label)) { cinema.draft?.original.sounds.remove(at: $0) }
                            }
                            if !current.original.missing.isEmpty, current.original.sounds.isEmpty {
                                Text("This film will be silent. Its sound is in \(current.original.missing.formatted()), which macOS can't read.")
                                    .font(.system(size: 13, weight: .medium)).foregroundStyle(Palette.bad)
                            } else if !current.original.missing.isEmpty {
                                Text("This film also has sound in \(current.original.missing.formatted()), which macOS can't read. It stays out.")
                                    .font(.system(size: 12)).foregroundStyle(Palette.quiet)
                            }
                            if current.original.way == .heavy {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("Picture").font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.quiet)
                                    Choice(options: [(false, "Smooth for everyone"), (true, "Original quality")], selection: draft.isUntouched)
                                    Text(current.isUntouched ? "Viewers need a fast connection, about \(current.original.bitrate * 3 / 2_000_000) Mbit/s." + (current.place == .mac ? " It uses up your credit faster." : "")
                                         : "This film is very large. It is converted first, which takes a while.")
                                        .font(.system(size: 12)).foregroundStyle(Palette.quiet)
                                }
                            } else if current.original.way == .convert {
                                Text("Browsers can't play this kind of picture, so it is converted first. That takes a while.").font(.system(size: 12)).foregroundStyle(Palette.quiet)
                            }
                            tracks("Captions", current.original.captions.map(\.label), remove: { cinema.draft?.original.captions.remove(at: $0) }, add: { isAddingCaptions = true })
                            Toggle(isOn: draft.asksForNotes) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Let viewers send notes").font(.system(size: 14, weight: .semibold))
                                    Text("Viewers can write about any moment and send it to you.").font(.system(size: 12)).foregroundStyle(Palette.quiet)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .toggleStyle(.switch).controlSize(.small).tint(Palette.bulb)
                        }
                        .padding(2)
                    }
                    .scrollIndicators(.never).scrollBounceBehavior(.basedOnSize)
                    if current.place == .storage, cinema.storage == nil {
                        Button("Connect storage") { cinema.sheet = .storage }.buttonStyle(Primary(large: true))
                    } else {
                        Button("Create the link") { cinema.start() }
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
                        cinema.draft?.original.captions.append(try Captions(file: file))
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
            if let player {
                Preview(player: player)
            } else if let poster = current.poster {
                Image(nsImage: poster).resizable().aspectRatio(contentMode: .fit)
            }
        }
        .aspectRatio(max(0.9, Double(current.info.width) / Double(max(current.info.height, 1))), contentMode: .fit)
        .frame(maxWidth: .infinity, maxHeight: 400)
        .overlay {
            if player == nil {
                Button { play(current) } label: {
                    Image(systemName: "play.fill").font(.system(size: 24)).foregroundStyle(.white)
                        .offset(x: 2).frame(width: 74, height: 74).background(.ultraThinMaterial, in: .circle).environment(\.colorScheme, .dark)
                        .frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(.rect)
                }
                .buttonStyle(.plain).accessibilityLabel("Play")
            }
        }
        .clipShape(.rect(cornerRadius: 14))
        .onChange(of: current.original.film) { stop() }
        .onChange(of: current.posterAt) { stop() }
        .onDisappear(perform: stop)
        #if DEBUG
        .task { if UserDefaults.standard.bool(forKey: "debugPlay") { play(current) } }
        #endif
        .shadow(color: .black.opacity(0.35), radius: 28, y: 12)
    }

    private func play(_ current: Draft) {
        player = AVPlayer(url: current.original.film)
        player?.play()
    }

    private func stop() {
        player?.pause()
        player = nil
    }

    private func facts(_ d: Draft) -> String {
        "\(clock(d.info.duration)) · \(d.info.width) × \(d.info.height) · \(Int(d.info.frameRate.rounded())) frames/s" + (d.info.hasAudio ? "" : " · no sound") + (d.original.chapters.isEmpty ? "" : " · \(d.original.chapters.count) chapters")
            + " · about \(d.bytes.fileSize)" + (d.place == .mac ? "" : " online")
    }

    /// The languages that viewers can choose. A click takes one away.
    private func tracks(_ name: String, _ labels: [String], remove: @escaping (Int) -> Void, add: (() -> Void)? = nil) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(name).font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.quiet)
            Flow(spacing: 8) {
                ForEach(Array(labels.enumerated()), id: \.offset) { index, label in
                    Button { remove(index) } label: { Label(label, systemImage: "xmark").lineLimit(1) }
                        .buttonStyle(Secondary()).accessibilityLabel("Remove \(label), \(name)")
                }
                if let add { Button(labels.isEmpty ? "Add an SRT or VTT file" : "Add", action: add).buttonStyle(Secondary()) }
            }
        }
    }
}

/// SwiftUI has a player too, but it crashes when nothing else in the app uses AVKit.
private struct Preview: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) { view.player = player }
}
