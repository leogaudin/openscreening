import ScreeningKit
import SwiftUI

/// Files that viewers can save from a film's page.
struct DownloadsSheet: View {
    let cinema: Cinema
    let film: Film
    @State private var downloads: [Download] = []
    @State private var isAdding = false
    @State private var isTargeted = false
    @State private var progress: Double?
    @State private var trouble: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Files to download").font(.system(size: 22, weight: .bold)).tracking(-0.4)
                Text("Viewers of “\(film.title)” can save these, for example the film in full quality.").font(.system(size: 13)).foregroundStyle(Palette.quiet)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 0) {
                ForEach(downloads) { file in
                    HStack(spacing: 12) {
                        Image(systemName: "doc").foregroundStyle(Palette.quiet)
                        Text(file.name).font(.system(size: 14, weight: .medium)).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(file.size.fileSize).font(.system(size: 12)).foregroundStyle(Palette.quiet)
                        Button { work { try await cinema.withdraw(file, from: current) } } label: { Image(systemName: "xmark") }
                            .buttonStyle(.plain).foregroundStyle(Palette.quiet).accessibilityLabel("Remove \(file.name)")
                    }
                    .padding(.horizontal, 14).frame(height: 44)
                    Divider().overlay(Palette.hairline)
                }
                Button { isAdding = true } label: {
                    Label(progress.map { "Locking and uploading, \(Int($0 * 100)) %" } ?? "Drop files here, or choose them", systemImage: "plus")
                        .font(.system(size: 13, weight: .medium)).frame(maxWidth: .infinity).frame(height: downloads.isEmpty ? 110 : 48).contentShape(.rect)
                }
                .buttonStyle(.plain).foregroundStyle(Palette.bulbText)
            }
            .background(isTargeted ? Palette.bulb.opacity(0.13) : Palette.panel, in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(isTargeted ? Palette.bulb : Palette.hairline, lineWidth: isTargeted ? 1.5 : 1))
            if let trouble { Text(trouble).font(.system(size: 13)).foregroundStyle(Palette.bad).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Text("Locked with the same key as the film.").font(.system(size: 12)).foregroundStyle(Palette.quiet)
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(Primary()).keyboardShortcut(.defaultAction)
            }
        }
        .padding(28).frame(width: 480).background(Palette.wall).foregroundStyle(Palette.ink)
        .disabled(progress != nil)
        .onAppear { downloads = cinema.library.downloads(film) }
        .dropDestination(for: URL.self) { urls, _ in add(urls); return true } isTargeted: { isTargeted = $0 }
        .fileImporter(isPresented: $isAdding, allowedContentTypes: [.data], allowsMultipleSelection: true) { if case .success(let urls) = $0 { add(urls) } }
    }

    /// The film as the library has it now: every change makes a new one.
    private var current: Film { cinema.films.first { $0.id == film.id } ?? film }

    private func add(_ urls: [URL]) {
        work {
            for url in urls { try await cinema.offer(url, with: current) { share in Task { @MainActor in if progress != nil { progress = share } } } }
        }
    }

    private func work(_ job: @escaping @MainActor () async throws -> Void) {
        progress = 0
        trouble = nil
        Task {
            do { try await job() } catch { trouble = error.localizedDescription }
            downloads = cinema.library.downloads(film)
            progress = nil
        }
    }
}
