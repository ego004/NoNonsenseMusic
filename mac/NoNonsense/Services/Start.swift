import Foundation

/// One tap to music (24 Dec): Home's Play and moods, Search's mix, the command field's moods. The answer of an older tap
/// is dropped when something else was chosen to play meanwhile (Player.choices).
enum Start {
    /// A song you love, alone: Autoplay goes on from it. With no answer soon (no server), what this device has instead:
    /// your downloads, else the songs you liked, else those you played.
    static func loved(_ player: Player, _ library: LibraryStore, _ downloads: DownloadStore) async {
        player.choices += 1
        let mine = player.choices
        var songs: [Track]
        if let song = await answer(within: .seconds(4), API.start) {
            songs = [Track(song)]
        } else {
            songs = [downloads.tracks, library.liked, library.recentQueue].first { !$0.isEmpty }?.shuffled() ?? []
        }
        if mine == player.choices, !songs.isEmpty { player.play(songs) }
    }

    /// Songs for a mood, or for any `words` about one; `name` is what a problem calls it.
    static func mood(_ player: Player, _ words: String, name: String? = nil) async {
        player.choices += 1
        let mine = player.choices
        do {
            let songs = try await API.mood(words).map(Track.init)
            guard mine == player.choices else { return }
            guard !songs.isEmpty else { player.say("No songs found for “\(name ?? words)”."); return }
            player.playInOrder(songs)
        } catch {
            if mine == player.choices { player.say("Couldn't get songs for “\(name ?? words)”. Try again in a moment.") }
        }
    }

    /// What `ask` gives, or nil when it fails or takes longer than `limit`.
    private static func answer<T: Sendable>(within limit: Duration, _ ask: @escaping @Sendable () async throws -> T) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { try? await ask() }
            group.addTask { try? await Task.sleep(for: limit); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
