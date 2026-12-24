import SwiftUI

// One tap to music, on the Mac and the iPhone (24 Dec): Home's Play and moods, and Search's mix.

extension EnvironmentValues {
    /// Set on Search's results: a song played, liked, queued or kept from there goes into Recent Searches.
    @Entry var fromSearch = false
}

/// Home's first row: Play (a song you love, then Autoplay from it) and the moods. Someone new has nothing to love yet, and
/// starts from a mood.
struct StartPills: View {
    @Environment(Player.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(DownloadStore.self) private var downloads
    @State private var asking: String?                       // the pill whose songs are on their way

    /// Whether there is anything to show.
    static func any(_ library: LibraryStore) -> Bool { canPlay(library) || !library.moods.isEmpty }
    private static func canPlay(_ library: LibraryStore) -> Bool { !library.liked.isEmpty || !library.recent.isEmpty }

    var body: some View {
        HStack(spacing: 8) {
            if Self.canPlay(library) {
                pill("Play", filled: true) { await Start.loved(player, library, downloads) }
            }
            ForEach(library.moods, id: \.self) { mood in
                pill(mood.name) { await Start.mood(player, mood.words, name: mood.name) }
            }
        }
    }

    private func pill(_ name: String, filled: Bool = false, start: @escaping () async -> Void) -> some View {
        Button {
            asking = name
            Task {
                await start()
                if asking == name { asking = nil }
            }
        } label: {
            HStack(spacing: 7) {
                if filled { Image(systemName: "play.fill").imageScale(.small) }
                Text(name)
            }
            .words(.body, .semibold)
            .foregroundStyle(filled ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .opacity(asking == name ? 0.25 : 1)              // in place, faint: the row does not move while its songs are asked for
            .overlay { if asking == name { ProgressView().controlSize(.small) } }
            .padding(.horizontal, filled ? 20 : 16)
            .frame(height: Self.height)
            .background(filled ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary.opacity(0.08)), in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(filled ? "Play music you love" : "Play \(name)")
    }

    #if os(macOS)
    static let height: CGFloat = 36
    #else
    static let height: CGFloat = 44
    #endif
}

/// Search's offer when the words name no artist or song: a mix of the songs on playlists people named with them.
struct MixRow: View {
    let words: String
    @Environment(Player.self) private var player
    @State private var asking = false

    var body: some View {
        Button {
            asking = true
            Task { await Start.mood(player, words); asking = false }
        } label: {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.tint.opacity(0.14))
                    .overlay {
                        if asking { ProgressView().controlSize(.small) } else { Image(systemName: "play.fill").foregroundStyle(.tint) }
                    }
                    .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Mix: \(words)").words(.body, .medium).lineLimit(1)
                    Text("Songs from playlists with these words").words(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(asking)
        .accessibilityLabel("Play a mix for \(words)")
    }
}

private extension View {
    /// The Mac's text follows Settings › Appearance › Text size; the iPhone's follows the system's.
    func words(_ style: Font.TextStyle, _ weight: Font.Weight = .regular) -> some View {
        #if os(macOS)
        textStyle(style, weight: weight)
        #else
        font(.system(style).weight(weight))
        #endif
    }
}
