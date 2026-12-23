import ScreeningKit
import SwiftUI

/// Who may watch a film.
struct Audience: View {
    @Binding var kind: Film.Kind
    @Binding var password: String
    let place: Film.Place

    static func isComplete(_ kind: Film.Kind, _ password: String) -> Bool { kind != .password || password.count >= 8 }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Who can watch").font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.quiet)
            // The key of an open film would pass the relay, which must not be able to open anything.
            ForEach(Film.Kind.allCases.filter { place == .storage || $0 != .open }, id: \.self) { option in
                let isOn = kind == option
                Button { kind = option } label: {
                    HStack(spacing: 12) {
                        Image(systemName: option.icon).font(.system(size: 15, weight: .medium)).frame(width: 22)
                            .foregroundStyle(isOn ? Palette.bulbText : Palette.quiet)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(option.name).font(.system(size: 14, weight: .semibold))
                            Text(option.explanation(at: place)).font(.system(size: 12)).foregroundStyle(Palette.quiet).fixedSize(horizontal: false, vertical: true)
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
            if kind == .password {
                HStack(alignment: .bottom, spacing: 8) {
                    Field(name: "Password, 8 letters or more", text: $password)
                    Button { password = Draft.words() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(Secondary()).accessibilityLabel("New password")
                }
                .padding(.top, 4)
            }
        }
    }
}

/// Changes who may watch a film that is already online. Only its page is uploaded again.
struct AudienceSheet: View {
    let cinema: Cinema
    let film: Film
    @State private var kind: Film.Kind
    @State private var password = Draft.words()
    @State private var isSaving = false
    @State private var trouble: String?
    @Environment(\.dismiss) private var dismiss

    init(cinema: Cinema, film: Film) {
        (self.cinema, self.film) = (cinema, film)
        _kind = State(initialValue: film.kind)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(film.title).font(.system(size: 22, weight: .bold)).tracking(-0.4).lineLimit(1)
            Audience(kind: $kind, password: $password, place: film.place)
            Text("Someone who could already watch may have kept the key. To lock everyone out, take the film offline and add it again.")
                .font(.system(size: 12)).foregroundStyle(Palette.quiet).fixedSize(horizontal: false, vertical: true)
            if let trouble { Text(trouble).font(.system(size: 13)).foregroundStyle(Palette.bad) }
            HStack(spacing: 10) {
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(Secondary()).keyboardShortcut(.cancelAction)
                Button(kind == .password ? "Copy password and save" : "Save", action: save)
                    .buttonStyle(Primary()).keyboardShortcut(.defaultAction)
                    .disabled(isSaving || (kind == film.kind && kind != .password) || !Audience.isComplete(kind, password))
            }
        }
        .padding(28).frame(width: 440).background(Palette.wall).foregroundStyle(Palette.ink)
    }

    private func save() {
        isSaving = true
        Task {
            do {
                let access: Access = switch kind {
                case .link: .link
                case .password: .password(password)
                case .open: .open
                }
                try await cinema.change(film, access: access)
                // The password is stored nowhere: this is the last time anybody sees it.
                if kind == .password {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(password, forType: .string)
                }
                dismiss()
            } catch {
                trouble = error.localizedDescription
            }
            isSaving = false
        }
    }
}
