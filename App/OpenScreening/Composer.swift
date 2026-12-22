import ScreeningKit
import SwiftUI
import UniformTypeIdentifiers

/// Everything about one film before it goes online: how it looks on the left, who may watch on the right.
struct Composer: View {
    @Bindable var cinema: Cinema
    @State private var isAddingCaptions = false

    private var draft: Binding<Draft> {
        Binding(get: { cinema.draft! }, set: { cinema.draft = $0 })
    }

    var body: some View {
        if let current = cinema.draft {
            HStack(alignment: .top, spacing: 34) {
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
                    Text(facts(current)).font(.system(size: 12)).foregroundStyle(Palette.quiet)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity)

                VStack(alignment: .leading, spacing: 18) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 18) {
                            Field(name: "Title", text: draft.title)
                            Field(name: "By", text: draft.by, hint: "You or your studio")
                            Field(name: "Note", text: draft.note, hint: "Shown under the title")
                            captions(current)
                            audience(current)
                        }
                        .padding(2)
                    }
                    .scrollIndicators(.never)
                    if cinema.storage == nil {
                        Button("Connect storage") { cinema.isSettingUp = true }.buttonStyle(Primary(large: true)).frame(maxWidth: .infinity)
                    } else {
                        Button("Start the screening") { cinema.start() }
                            .buttonStyle(Primary(large: true)).keyboardShortcut(.defaultAction).frame(maxWidth: .infinity)
                            .disabled(current.title.isEmpty || (current.kind == .password && current.password.count < 8))
                    }
                }
                .frame(width: 350)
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
        .overlay {
            Image(systemName: "play.fill").font(.system(size: 24)).foregroundStyle(.white)
                .offset(x: 2).frame(width: 74, height: 74).background(.ultraThinMaterial, in: .circle).environment(\.colorScheme, .dark)
        }
        .clipShape(.rect(cornerRadius: 14))
        .shadow(color: .black.opacity(0.35), radius: 28, y: 12)
    }

    private func facts(_ d: Draft) -> String {
        "\(clock(d.info.duration)) · \(d.info.width) × \(d.info.height) · \(Int(d.info.frameRate.rounded())) frames/s" + (d.info.hasAudio ? "" : " · no sound")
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

    private func audience(_ current: Draft) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Who can watch").font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.quiet)
            ForEach(Film.Kind.allCases, id: \.self) { kind in
                let isOn = current.kind == kind
                Button { cinema.draft?.kind = kind } label: {
                    HStack(spacing: 12) {
                        Image(systemName: kind.icon).font(.system(size: 15, weight: .medium)).frame(width: 22)
                            .foregroundStyle(isOn ? Palette.bulbText : Palette.quiet)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(kind.name).font(.system(size: 14, weight: .semibold))
                            Text(kind.explanation).font(.system(size: 12)).foregroundStyle(Palette.quiet).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(12)
                    .background(isOn ? Palette.bulb.opacity(0.13) : Palette.panel, in: .rect(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(isOn ? Palette.bulb : Palette.hairline, lineWidth: isOn ? 1.5 : 1))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain).accessibilityAddTraits(isOn ? .isSelected : [])
            }
            if current.kind == .password {
                HStack(alignment: .bottom, spacing: 8) {
                    Field(name: "Password, 8 letters or more", text: draft.password)
                    Button { cinema.draft?.password = Draft.words() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(Secondary()).accessibilityLabel("New password")
                }
                .padding(.top, 4)
            }
        }
    }
}
