import Foundation
import Observation

/// Liked songs and recently played, kept in sync with the server.
@Observable
final class LibraryStore {
    private(set) var liked: [Track] = []
    private(set) var recent: [Track] = []
    /// What a tap on Home queues from Recently Played: the last 50. The whole list (200) would leave autoplay hours away.
    var recentQueue: [Track] { Array(recent.prefix(50)) }
    /// "source:id" of every listing of every liked song: a search result is liked
    /// if ANY of its listings is in here (search results have no song IDs yet).
    private(set) var likedKeys: Set<String> = []
    @ObservationIgnored private var songIDs: [String: UUID] = [:]      // listing key -> stored song id (no view reads it)

    func isLiked(_ track: Track) -> Bool { track.listings.contains { likedKeys.contains($0.key) } }

    /// The songs of yours this app holds: what you played lately first, then the downloads (they play with no server),
    /// the liked songs and the playlists opened since the app started. Search shows yours among them as you type, by
    /// the server's rule (Matching, #26), and they are all it finds with no server.
    func held(_ downloads: DownloadStore) -> [Track] {
        recent + downloads.tracks + liked + details.values.flatMap(\.tracks)
    }

    /// The server's last answers, and the version (Settings › Playback) the tracks were built for. Observation counts
    /// every assignment as a change, equal or not: assigning the same lists after every song start redrew every row,
    /// heart, shelf and the sidebar (audit, 7 Oct). Now only what changed is assigned.
    @ObservationIgnored private var lastLiked: [LibrarySong]?
    @ObservationIgnored private var lastRecent: [LibrarySong]?
    @ObservationIgnored private var builtExplicit = Track.prefersExplicit

    /// When `refresh` last asked: a list appearing within refreshFresh seconds of it shows what it has (#12: Home, Liked, Recent
    /// and Downloads each asked for the whole library, three requests, every time they appeared).
    @ObservationIgnored private var refreshed: Date?
    static let refreshFresh: TimeInterval = 30

    /// For a list appearing: the library again, unless it was asked moments ago.
    func refreshIfStale() async {
        if let refreshed, Date.now.timeIntervalSince(refreshed) < Self.refreshFresh { return }
        await refresh()
    }

    func refresh() async {
        refreshed = .now
        let mine = account
        do {
            async let likedSongs = API.liked()
            async let recentSongs = API.recent()
            let (l, r) = try await (likedSongs, recentSongs)
            guard mine == account else { return }
            apply(liked: l, recent: r)
        } catch {
            // a failure keeps the last good lists; the connection banner (Connectivity) says when the server is gone
        }
        await refreshPlaylists()
        await refreshHome()
    }

    // MARK: - Home's shelves and the search history (24 Dec)

    /// As the server last said, and as they are kept on disk.
    private nonisolated struct Home: Codable, Equatable, Sendable {
        var back: [LibrarySong] = [], missed: [LibrarySong] = [], searched: [LibrarySong] = []
        var new: [SearchSong] = []
        var moods: [Mood] = []
    }
    @ObservationIgnored private var home = Home()

    /// Songs lately liked or searched for: Home's Jump Back In.
    private(set) var back: [Track] = []
    /// Liked songs not heard for a month.
    private(set) var missed: [Track] = []
    /// The songs found by searching, the last first.
    private(set) var searched: [Track] = []
    /// Songs by artists new to you, the same all day.
    private(set) var new: [Track] = []
    private(set) var moods: [Mood] = []

    /// When the server last gave Home's shelves: they are asked for again after homeFresh seconds.
    @ObservationIgnored private var homeAnswered: Date?
    private static let homeFresh: TimeInterval = 600
    /// The searches the server has not answered yet, by song: each gives the song's id there, nil when it did not get it.
    @ObservationIgnored private var tellings: [String: Task<UUID?, Never>] = [:]

    /// Each by itself: one the server cannot give (or does not know, being older) leaves what is on screen.
    private func refreshHome() async {
        if let homeAnswered, Date.now.timeIntervalSince(homeAnswered) < Self.homeFresh { return }
        let mine = account
        async let shelves = try? API.home()
        async let searches = searchesTold()
        async let unheard = try? API.discover()
        if let h = await shelves, mine == account {
            homeAnswered = .now
            change { $0.back = h.back; $0.missed = h.missed; $0.moods = h.moods }
        }
        if let songs = await searches, mine == account {
            // one the server still does not have stays, on top
            change { $0.searched = $0.searched.filter { s in s.id == Self.unnamed && !songs.contains { Self.holds($0, Set(s.listings.map(\.key))) } } + songs }
        }
        if let songs = await unheard, mine == account { change { $0.new = songs } }
    }

    /// The server's search history, once it was told of the songs searched for while it was out of reach, the first one
    /// first: they were dropped at the next refresh.
    private func searchesTold() async -> [LibrarySong]? {
        let mine = account
        for song in home.searched.reversed() where song.id == Self.unnamed && tellings[Track(song).id] == nil {
            guard (try? await API.addSearched(song.listings)) != nil, mine == account else { break }
        }
        return try? await API.searched()
    }

    /// Only what changed is assigned (see lastLiked); `rebuild`: the other version plays now, so every track again.
    private func change(rebuild: Bool = false, _ edit: (inout Home) -> Void = { _ in }) {
        let old = home
        edit(&home)
        if rebuild || home.back != old.back { back = home.back.map(Track.init) }
        if rebuild || home.missed != old.missed { missed = home.missed.map(Track.init) }
        if rebuild || home.searched != old.searched { searched = home.searched.map(Track.init) }
        if rebuild || home.new != old.new { new = home.new.map(Track.init) }
        if home.moods != old.moods { moods = home.moods }
        if home != old { save() }
    }

    /// `songs` with `track` at the top, once; a new one without its id, which it gets once the server has it in the list.
    private func first(_ track: Track, in songs: [LibrarySong]) -> [LibrarySong] {
        let keys = Set(track.listings.map(\.key))
        return [songs.first { Self.holds($0, keys) } ?? stored(track).with(id: Self.unnamed)] + songs.filter { !Self.holds($0, keys) }
    }

    /// `track` was played, liked or queued from a search: first in the history and on Home at once. Nothing is said when
    /// the server does not get it: the song itself plays.
    func searchedFor(_ track: Track) async {
        let mine = account
        change { $0.searched = first(track, in: $0.searched); $0.back = first(track, in: $0.back) }
        let telling = Task { try? await API.addSearched(track.listings) }
        tellings[track.id] = telling
        let id = await telling.value
        guard mine == account else { return }
        if tellings[track.id] == telling { tellings[track.id] = nil }
        guard let id else { return }
        let keys = Set(track.listings.map(\.key))
        change { home in
            if let i = home.searched.firstIndex(where: { Self.holds($0, keys) }) { home.searched[i] = home.searched[i].with(id: id) }
        }
    }

    /// The same from a row's button: `fromSearch` is the row's own (EnvironmentValues.fromSearch), false in every other list.
    func chosen(_ track: Track, fromSearch: Bool) {
        if fromSearch { Task { await searchedFor(track) } }
    }

    /// Takes one song out of the search history, or (nil) all of them.
    func forgetSearched(_ track: Track? = nil) async {
        let before = home.searched, mine = account
        let keys = Set(track?.listings.map(\.key) ?? [])
        var id = before.first { Self.holds($0, keys) }?.id
        change { home in home.searched.removeAll { track == nil || Self.holds($0, keys) } }
        // one just added has no id until the server answers, and is there only from then
        if let track { if let telling = tellings[track.id] { id = await telling.value } }
        else { for telling in tellings.values { _ = await telling.value } }
        if track != nil, id == nil || id == Self.unnamed { return }              // it never got there
        do {
            try await API.forgetSearched(track == nil ? nil : id)
        } catch {
            guard mine == account else { return }
            change { $0.searched = before }
            show("Couldn't clear that from your searches: \(error.localizedDescription)")
        }
    }

    // MARK: - kept between launches (16 Dec)

    /// The server's last answers, on disk: the app opens on your library, not on an empty window while it is asked for.
    private nonisolated struct Saved: Codable, Sendable {
        let server: String
        let liked: [LibrarySong], recent: [LibrarySong], playlists: [PlaylistSummary]
        let home: Home?                          // nil in a file from before 24 Dec
    }
    private static let savedFile = TokenStore.appFolder.appending(path: "library.json")
    /// false in self-tests, whose accounts are new each run.
    @ObservationIgnored var keeps = true
    /// Sign-out moves it on: an answer asked for before is dropped, not shown to (or saved for) the next account.
    @ObservationIgnored private var account = 0
    @ObservationIgnored private var saveTurn: Task<Void, Never>?

    /// At launch: what was saved, unless the server has already answered.
    func restoreSaved() async {
        guard keeps, lastLiked == nil, lastRecent == nil else { return }
        let file = Self.savedFile
        let saved = await Task.detached(priority: .userInitiated) {
            (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }
        }.value
        guard let saved, saved.server == API.baseURL.absoluteString, lastLiked == nil, lastRecent == nil else { return }
        if playlists.isEmpty { playlists = saved.playlists }       // these first: applying the songs saves everything again
        if home == Home(), let kept = saved.home { change { $0 = kept } }
        apply(liked: saved.liked, recent: saved.recent)
    }

    private func save() {
        guard keeps, let liked = lastLiked, let recent = lastRecent else { return }
        let saved = Saved(server: API.baseURL.absoluteString, liked: liked, recent: recent, playlists: playlists, home: home)
        write { try? JSONEncoder().encode(saved).write(to: $0, options: .atomic) }
    }

    private func forgetSaved() {
        guard keeps else { return }
        write { try? FileManager.default.removeItem(at: $0) }
    }

    /// File changes one at a time and in order, off the main thread.
    private func write(_ work: @escaping @Sendable (URL) -> Void) {
        let previous = saveTurn, file = Self.savedFile
        saveTurn = Task.detached(priority: .utility) {
            await previous?.value
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            work(file)
        }
    }

    /// After a song starts: only Recently Played can have changed, and only at its top. One request instead of three
    /// (liked, recent, playlists), for five songs put before the ones held: all 200 are 329 KB, asked at every song.
    func refreshRecent() async {
        let mine = account
        guard let top = try? await API.recent(limit: lastRecent == nil ? 200 : 5), mine == account else { return }
        let ids = Set(top.map(\.id))
        apply(liked: nil, recent: Array((top + (lastRecent ?? []).filter { !ids.contains($0.id) }).prefix(200)))
    }

    /// After a ♥: only the liked songs can have changed (#12: the whole library was asked again).
    private func refreshLiked() async {
        let mine = account
        guard let l = try? await API.liked(), mine == account else { return }
        apply(liked: l, recent: nil)
    }

    /// nil: not asked this time, keep the last answer.
    private func apply(liked newLiked: [LibrarySong]?, recent newRecent: [LibrarySong]?) {
        let rebuild = Track.prefersExplicit != builtExplicit          // the other version plays now: every track again
        builtExplicit = Track.prefersExplicit
        if rebuild { change(rebuild: true) }
        var changed = false
        // a like or unlike still on its way is not in the server's list yet: it stays as the screen has it
        if let l = newLiked.map({ Self.liked(server: $0, pending: Array(pendingLikes.values)) }) ?? lastLiked,
           rebuild || l != lastLiked {
            liked = l.map(Track.init)
            lastLiked = l
            changed = true
        }
        if let r = newRecent ?? lastRecent, rebuild || r != lastRecent {
            recent = r.map(Track.init)
            lastRecent = r
            changed = true
        }
        // the hearts follow the server's liked list (this also undoes an optimistic like the server refused), but only
        // when it was just asked: from the last answer, a ♥ tapped as a song starts would empty again for a moment
        // (with the likes still on their way on top of it: a reload that came back before they reached the server emptied
        // their hearts until the last reload, which is why hearts tapped in quick succession took so long to show)
        if let l = newLiked {
            let keys = Self.hearts(server: Set(l.flatMap { $0.listings.map(\.key) }), pending: Array(pendingLikes.values))
            if keys != likedKeys { likedKeys = keys }
        }
        guard changed else { return }
        save()
        songIDs = [:]
        for song in (lastLiked ?? []) + (lastRecent ?? []) where song.id != Self.unnamed {
            for listing in song.listings { songIDs[listing.key] = song.id }
        }
    }

    /// A song's id before the server has named it.
    private static let unnamed = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    /// A song as the server will store it, for a row shown before it has.
    private func stored(_ track: Track) -> LibrarySong {
        LibrarySong(id: track.listings.lazy.compactMap({ self.songIDs[$0.key] }).first ?? Self.unnamed, title: track.title,
                    artists: track.artists, duration: track.duration, best: track.best, listings: track.listings,
                    image: track.image?.absoluteString, liked: isLiked(track), at: nil)
    }

    private nonisolated static func holds(_ song: LibrarySong, _ keys: Set<String>) -> Bool {
        song.listings.contains { keys.contains($0.key) }
    }

    private func dropFromLiked(_ keys: Set<String>) {
        lastLiked?.removeAll { Self.holds($0, keys) }
        liked.removeAll { $0.listings.contains { keys.contains($0.key) } }
    }

    /// Only into a list that has been loaded: one song is not your Liked Songs.
    private func putInLiked(_ song: LibrarySong, at index: Int) {
        guard let list = lastLiked, !list.contains(where: { Self.holds($0, Set(song.listings.map(\.key))) }) else { return }
        let i = min(index, list.count)
        lastLiked?.insert(song, at: i)
        liked.insert(Track(song), at: min(i, liked.count))
    }

    @ObservationIgnored private var messageTimer: Task<Void, Never>?

    /// A library problem shown above the player bar for 5 s.
    private(set) var message: String?
    /// The message's symbol: a warning for problems, a tick for "Added to …".
    private(set) var messageSymbol = "exclamationmark.triangle.fill"

    /// A message from elsewhere (downloads), on the same line above the player bar.
    func notify(_ text: String, symbol: String) { show(text, symbol: symbol) }

    private func show(_ text: String, symbol: String = "exclamationmark.triangle.fill") {
        message = text
        messageSymbol = symbol
        messageTimer?.cancel()
        messageTimer = Task {
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { message = nil }
        }
    }

    func toggleLike(_ track: Track) async {
        let wasLiked = isLiked(track)
        // the heart and Liked Songs change now; the server catches up (17 Dec: the list waited for the like and then for
        // every liked song to be downloaded again)
        let keys = Set(track.listings.map(\.key))
        let index = lastLiked?.firstIndex { Self.holds($0, keys) }
        let taken = index.flatMap { lastLiked?[$0] }
        let song = wasLiked ? nil : stored(track)
        if wasLiked { likedKeys.subtract(keys); dropFromLiked(keys) }
        else {
            likedKeys.formUnion(keys)
            if let song { putInLiked(song, at: 0) }
            change { $0.back = first(track, in: $0.back) }                   // Home has it at once too
        }
        pendingLikes[track.id] = PendingLike(keys: keys, liked: !wasLiked, song: song)
        likePresses[track.id, default: 0] += 1
        let press = likePresses[track.id]
        // one song's likes and unlikes take turns: an unlike sent while the like was still on its way had no song id
        // yet, so it never reached the server and the next refresh filled the heart again (audit, 7 Oct)
        let previous = likeTurns[track.id]
        let turn = Task { @MainActor in
            await previous?.value
            do {
                if wasLiked, let id = track.listings.lazy.compactMap({ self.songIDs[$0.key] }).first {
                    try await API.unlike(id)
                } else if !wasLiked {
                    let id = try await API.like(track.listings)
                    track.listings.forEach { self.songIDs[$0.key] = id }      // an unlike right after has its id
                    if let i = self.lastLiked?.firstIndex(where: { $0.id == Self.unnamed && Self.holds($0, keys) }),
                       let row = self.lastLiked?[i] {
                        self.lastLiked?[i] = row.with(id: id)
                    }
                }
            } catch {
                // the server never got it: back to what it was, unless a newer press has decided since
                if self.likePresses[track.id] == press {
                    self.pendingLikes[track.id] = nil
                    if wasLiked {
                        self.likedKeys.formUnion(keys)
                        if let taken, let index { self.putInLiked(taken, at: index) }
                    } else {
                        self.likedKeys.subtract(keys)
                        self.dropFromLiked(keys)
                    }
                }
                self.show(wasLiked ? "Couldn't unlike “\(track.title)”: \(error.localizedDescription)"
                                   : "Couldn't like “\(track.title)”: \(error.localizedDescription)")
            }
        }
        likeTurns[track.id] = turn
        await turn.value
        guard likeTurns[track.id] == turn else { return }
        likeTurns[track.id] = nil
        pendingLikes[track.id] = nil
        save()                                     // the list on screen is already right: nothing is downloaded again
    }
    @ObservationIgnored private var likePresses: [String: Int] = [:]
    @ObservationIgnored private var likeTurns: [String: Task<Void, Never>] = [:]
    /// Hearts pressed and not yet answered, by song: what they should show whatever a reload says meanwhile.
    @ObservationIgnored private var pendingLikes: [String: PendingLike] = [:]

    /// The server's Liked Songs, with the likes (and unlikes) still on their way applied over it.
    nonisolated static func liked(server: [LibrarySong], pending: [PendingLike]) -> [LibrarySong] {
        var list = server
        for like in pending {
            if !like.liked { list.removeAll { holds($0, like.keys) } }
            else if let song = like.song, !list.contains(where: { holds($0, like.keys) }) { list.insert(song, at: 0) }
        }
        return list
    }

    /// The server's liked list, with the likes (and unlikes) still on their way applied over it.
    nonisolated static func hearts(server: Set<String>, pending: [PendingLike]) -> Set<String> {
        var keys = server
        for like in pending { if like.liked { keys.formUnion(like.keys) } else { keys.subtract(like.keys) } }
        return keys
    }

    // MARK: - playlists (MUS-2)

    private(set) var playlists: [PlaylistSummary] = []
    /// Each opened playlist's rows, as last loaded. Every change reloads the playlist it touched.
    private(set) var details: [UUID: PlaylistDetail] = [:]
    /// Asks RootView for the "New Playlist" sheet: from the sidebar's +, ⌘N, or a song's "Add to Playlist › New Playlist…".
    var newPlaylistRequest: NewPlaylistRequest?
    /// Asks RootView for the "Add to Playlist" picker for a song (a song's menu, on the Mac).
    var addToPlaylistRequest: Track?
    /// Ask RootView for the rename sheet, or the "Delete …?" question (from the sidebar or the playlist screen).
    var renameRequest: PlaylistSummary?
    var deleteRequest: PlaylistSummary?
    /// The Player sets this: a changed playlist reaches the playing queue when the queue came from it.
    @ObservationIgnored var playlistChanged: ((PlaylistDetail) -> Void)?
    /// Which list the queue came from ("playlist:<id>"), so a song added to the playlist that is playing reaches the queue
    /// even when this app has not opened it (a queue restored from last time).
    @ObservationIgnored var playingSource: (() -> String?)?

    struct NewPlaylistRequest: Identifiable {
        let id = UUID()
        let track: Track?          // a song to add once it exists
    }

    /// Your own, in your order (the sidebar's drag reorders these), then the ones shared with you: the server lists
    /// them in that order (AUTH-3).
    var ownPlaylists: [PlaylistSummary] { playlists.filter(\.isOwner) }
    var sharedPlaylists: [PlaylistSummary] { playlists.filter { !$0.isOwner } }

    /// The session ended: nothing of that account stays on screen for the next one.
    func clear() {
        account += 1
        liked = []; recent = []; likedKeys = []; songIDs = [:]
        lastLiked = nil; lastRecent = nil
        home = Home(); homeAnswered = nil; tellings = [:]
        back = []; missed = []; searched = []; new = []; moods = []
        forgetSaved()                                              // the next account does not see this one's
        playlists = []; details = [:]; localEdits = [:]
        likeTurns = [:]; likePresses = [:]; pendingLikes = [:]; membership = nil
        newPlaylistRequest = nil; renameRequest = nil; deleteRequest = nil; shareRequest = nil; leaveRequest = nil
        messageTimer?.cancel(); message = nil
    }

    func refreshPlaylists() async {
        // a failure keeps the last good list; the same list is not assigned again (the sidebar and Home would redraw)
        let mine = account
        if let fresh = try? await API.playlists(), mine == account, fresh != playlists { playlists = fresh; save() }
    }

    /// Loads one playlist's rows. False: it no longer exists (deleted, maybe on another device).
    @discardableResult
    func loadPlaylist(_ id: UUID) async -> Bool {
        let edits = localEdits[id, default: 0]
        do {
            let detail = try await API.playlist(id)
            // an edit made on screen while this was on its way (a drag just before a slow load landed) is newer than
            // this answer: keep the screen; the edit's own request brings the server along (audit, 7 Oct)
            guard localEdits[id, default: 0] == edits else { return true }
            if details[id] != detail { details[id] = detail }     // opening an unchanged playlist redraws nothing
            playlistChanged?(detail)
            return true
        } catch API.Failure.http(404, _) {
            // deleted, or no longer shared with you (on another device, or by its owner): gone from the list too
            details[id] = nil
            await refreshPlaylists()
            return false
        } catch {
            show("Couldn't open the playlist: \(error.localizedDescription)")
            return true
        }
    }

    /// nil when it worked; otherwise the reason, for the sheet to show under the name ("A playlist with this name already exists").
    func createPlaylist(named name: String, adding track: Track? = nil) async -> String? {
        do {
            let playlist = try await API.createPlaylist(named: name)
            await refreshPlaylists()
            if let track { await add(track, to: playlist, allowDuplicate: true) }   // new: empty, nothing to check
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func renamePlaylist(_ playlist: PlaylistSummary, to name: String) async -> String? {
        do {
            _ = try await API.renamePlaylist(playlist.id, to: name)
            await refreshPlaylists()
            if details[playlist.id] != nil { await loadPlaylist(playlist.id) }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Your pinned albums (playlists of kind "album"), in your order.
    var pinnedAlbums: [PlaylistSummary] { playlists.filter { $0.isOwner && $0.isAlbum } }

    /// Your pinned copy of a source's album, if you pinned it.
    func pinned(_ album: AlbumRef) -> PlaylistSummary? {
        playlists.first { $0.isAlbum && $0.source == album.source && $0.sourceID == album.id }
    }

    /// Copies the album into your playlists as a pinned album, shown on Home.
    func pin(_ album: AlbumRef) async {
        do {
            _ = try await API.pinAlbum(album)
            await refreshPlaylists()
            show("Pinned “\(album.title)” to Home", symbol: "pin.fill")
        } catch API.Failure.http(409, _) {
            await refreshPlaylists()                      // pinned on another device: show it as pinned here too
        } catch {
            show("Couldn't pin “\(album.title)”: \(error.localizedDescription)")
        }
    }

    /// Removes a pinned album (its songs stay in your library).
    func unpin(_ album: PlaylistSummary) async {
        do {
            try await API.deletePlaylist(album.id)
            playlists.removeAll { $0.id == album.id }
            details[album.id] = nil
            show("Unpinned “\(album.name)”", symbol: "pin.slash")
        } catch {
            show("Couldn't unpin “\(album.name)”: \(error.localizedDescription)")
        }
    }

    func deletePlaylist(_ playlist: PlaylistSummary) async {
        do {
            try await API.deletePlaylist(playlist.id)
            playlists.removeAll { $0.id == playlist.id }
            details[playlist.id] = nil
            show("Deleted “\(playlist.name)”", symbol: "trash")
        } catch {
            show("Couldn't delete “\(playlist.name)”: \(error.localizedDescription)")
        }
    }

    /// The rows of `playlist` that are this song, by any of its copies; empty when it is not there, nil while the playlist's
    /// rows have not been loaded yet (`loadMembership`).
    func entries(of track: Track, in playlist: PlaylistSummary) -> [PlaylistEntry]? {
        guard let detail = details[playlist.id] else { return nil }
        let keys = Set(track.listings.map(\.key))
        return detail.items.filter { entry in entry.song.listings.contains { keys.contains($0.key) } }
    }

    /// Which playlists have one song, as the server said for it: what the picker ticks without loading every playlist.
    struct Membership: Equatable { let song: String; var rows: [UUID: [UUID]] }
    private(set) var membership: Membership?

    /// The rows of `playlist` that hold the song; nil while that is not known.
    func itemIDs(of track: Track, in playlist: PlaylistSummary) -> [UUID]? {
        if let rows = entries(of: track, in: playlist) { return rows.map(\.itemID) }
        guard let membership, membership.song == track.id, playlist.canEdit else { return nil }
        return membership.rows[playlist.id] ?? []
    }

    /// Learns which playlists have the song: one question to the server, for the playlists not already loaded. A server
    /// from before that question, each of those playlists is loaded instead.
    func loadMembership(of track: Track) async {
        let missing = playlists.filter { $0.canEdit && details[$0.id] == nil }.map(\.id)
        guard !missing.isEmpty else { return }
        let mine = account
        if let rows = try? await API.containing(track.listings) {
            guard mine == account else { return }
            membership = Membership(song: track.id,
                                    rows: Dictionary(rows.map { ($0.playlistID, $0.itemIDs) }, uniquingKeysWith: +))
            return
        }
        let loading = missing.map { id in Task { @MainActor in _ = await self.loadPlaylist(id) } }
        for task in loading { await task.value }
    }

    private func tick(_ track: Track, _ playlist: UUID, _ change: ([UUID]) -> [UUID]) {
        guard membership?.song == track.id else { return }
        // read, then write: `membership?.rows[…] = change(membership?.rows[…])` reads it while it is being written, which
        // Swift stops the app for ("Fatal access conflict", 17 Dec)
        let rows = change(membership?.rows[playlist] ?? [])
        membership?.rows[playlist] = rows
    }

    /// A change to a playlist's rows on screen only: a load that left before it must not undo it.
    private func showRows(_ playlist: UUID, _ change: ([PlaylistEntry]) -> [PlaylistEntry]) {
        guard let detail = details[playlist] else { return }
        localEdits[playlist, default: 0] += 1
        details[playlist] = detail.with(items: change(detail.items))
    }

    /// The playlist's count and length on screen, until the server's own list arrives.
    private func count(_ playlist: UUID, by n: Int, seconds: Int) {
        guard let i = playlists.firstIndex(where: { $0.id == playlist }) else { return }
        playlists[i].songCount += n
        playlists[i].duration += n * seconds
    }

    /// Adds the song unless the playlist already has it: then it says so and adds nothing (`allowDuplicate`: the picker's
    /// "Add Again", after asking; a song added twice is two rows). The row, the count and the tick show before the server
    /// answers (17 Dec: they came four requests later), and are taken out again if it refuses.
    func add(_ track: Track, to playlist: PlaylistSummary, allowDuplicate: Bool = false) async {
        if !allowDuplicate {
            if itemIDs(of: track, in: playlist) == nil { await loadMembership(of: track) }
            if let already = itemIDs(of: track, in: playlist), !already.isEmpty {
                show("“\(track.title)” is already in “\(playlist.name)”", symbol: "exclamationmark.circle.fill")
                return
            }
        }
        let temporary = UUID()
        let song = stored(track)
        showRows(playlist.id) { $0 + [PlaylistEntry(itemID: temporary, song: song)] }
        tick(track, playlist.id) { $0 + [temporary] }
        count(playlist.id, by: 1, seconds: track.duration)
        show("Added to “\(playlist.name)”", symbol: "checkmark.circle.fill")
        do {
            let ref = try await API.add(track.listings, to: playlist.id)
            tick(track, playlist.id) { $0.map { $0 == temporary ? ref.itemID : $0 } }
            if let detail = details[playlist.id] {
                // with its real id: a queue playing this playlist gets the song too
                let others = detail.items.filter { $0.itemID != temporary && $0.itemID != ref.itemID }
                update(detail.with(items: others + [PlaylistEntry(itemID: ref.itemID, song: song.with(id: ref.songID))]))
            } else if playingSource?() == "playlist:\(playlist.id.uuidString)" {
                await loadPlaylist(playlist.id)   // playing it without having opened it: the queue still gets the song
            }
            await refreshPlaylists()
        } catch {
            showRows(playlist.id) { $0.filter { $0.itemID != temporary } }
            tick(track, playlist.id) { $0.filter { $0 != temporary } }
            count(playlist.id, by: -1, seconds: track.duration)
            show("Couldn't add to “\(playlist.name)”: \(error.localizedDescription)")
        }
    }

    func remove(_ entry: PlaylistEntry, from playlistID: UUID) async {
        await remove(item: entry.itemID, titled: entry.song.title, from: playlistID)
    }

    /// Takes the row out at once, then tells the server; a failure brings it back.
    func remove(item: UUID, titled title: String, from playlistID: UUID) async {
        if let detail = details[playlistID] {
            update(detail.with(items: detail.items.filter { $0.itemID != item }))
        }
        membership?.rows[playlistID]?.removeAll { $0 == item }
        do {
            try await API.remove(item: item, from: playlistID)
        } catch {
            show("Couldn't remove “\(title)”: \(error.localizedDescription)")
            await loadPlaylist(playlistID)
        }
        await refreshPlaylists()
    }

    /// A drag in the playlist screen. The rows move at once; the server gets the moved row's new neighbours
    /// (one row changes there). A failure reloads the server's order.
    func moveItems(in playlistID: UUID, from source: IndexSet, to destination: Int) async {
        guard let detail = details[playlistID], source.count == 1, let from = source.first else { return }
        let moved = detail.items[from].itemID
        var items = detail.items
        items.move(fromOffsets: source, toOffset: destination)
        guard let k = items.firstIndex(where: { $0.itemID == moved }), k != from else { return }
        update(detail.with(items: items))
        do {
            try await API.move(item: moved, in: playlistID,
                               top: k > 0 ? items[k - 1].itemID : nil,
                               bottom: k + 1 < items.count ? items[k + 1].itemID : nil)
        } catch {
            show("Couldn't move “\(detail.items[from].song.title)”: \(error.localizedDescription)")
            await loadPlaylist(playlistID)
        }
    }

    /// A drag in the sidebar's Playlists section: the same, for the order of your own playlists (offsets count in
    /// `ownPlaylists`). Shared ones keep their owner's order, and the server refuses them as neighbours.
    func movePlaylists(from source: IndexSet, to destination: Int) async {
        guard source.count == 1, let from = source.first else { return }
        var order = ownPlaylists
        let moved = order[from].id
        order.move(fromOffsets: source, toOffset: destination)
        guard let k = order.firstIndex(where: { $0.id == moved }), k != from else { return }
        playlists = order + sharedPlaylists
        do {
            try await API.move(playlist: moved, top: k > 0 ? order[k - 1].id : nil,
                               bottom: k + 1 < order.count ? order[k + 1].id : nil)
        } catch {
            show("Couldn't move the playlist: \(error.localizedDescription)")
            await refreshPlaylists()
        }
    }

    // MARK: - sharing (AUTH-3)

    /// Asks RootView for the Share sheet (the owner's), or the "Leave …?" question (a member's).
    var shareRequest: PlaylistSummary?
    var leaveRequest: PlaylistSummary?

    /// The owner shares a playlist by username, as "viewer" or "editor"; sharing again changes the role. nil when it
    /// worked; else the server's reason for the sheet to show ("No account with that username").
    func share(_ playlist: PlaylistSummary, with username: String, role: String) async -> String? {
        do {
            try await API.share(playlist.id, with: username, role: role)
            show("Shared “\(playlist.name)” with \(username)", symbol: "person.2.fill")
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// The owner makes a playlist public (anyone signed in can open it by its id) or private again.
    func setPublic(_ playlist: PlaylistSummary, _ isPublic: Bool) async {
        do {
            try await API.setPublic(playlist.id, isPublic)
            show(isPublic ? "“\(playlist.name)” is public" : "“\(playlist.name)” is private", symbol: isPublic ? "globe" : "lock.fill")
        } catch {
            show("Couldn't change “\(playlist.name)”: \(error.localizedDescription)")
        }
        await refreshPlaylists()
        if details[playlist.id] != nil { await loadPlaylist(playlist.id) }
    }

    /// A member leaves a playlist shared with them: it goes from their list; the owner's stays.
    func leave(_ playlist: PlaylistSummary) async {
        do {
            // your own id: leaving is removing a member, by id (one request more; leaving is rare)
            let me = try await API.me()
            try await API.removeMember(me.id, from: playlist.id)
            playlists.removeAll { $0.id == playlist.id }
            details[playlist.id] = nil
            show("Left “\(playlist.name)”", symbol: "rectangle.portrait.and.arrow.right")
        } catch {
            show("Couldn't leave “\(playlist.name)”: \(error.localizedDescription)")
        }
    }

    private func update(_ detail: PlaylistDetail) {
        localEdits[detail.id, default: 0] += 1
        details[detail.id] = detail
        playlistChanged?(detail)
    }
    /// Edits made on screen per playlist, so a load that left before one cannot undo it (`loadPlaylist`).
    @ObservationIgnored private var localEdits: [UUID: Int] = [:]
}

/// A ♥ pressed and not yet answered by the server: the copies' keys of the song, and whether it is now liked.
nonisolated struct PendingLike: Sendable {
    let keys: Set<String>
    let liked: Bool
    var song: LibrarySong? = nil     // a like's row, for Liked Songs
}
