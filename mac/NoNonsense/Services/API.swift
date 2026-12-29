import Foundation

/// Every call the app makes to your FastAPI server.
enum API {
    nonisolated static let defaultServer = "http://127.0.0.1:8000"

    static var baseURL: URL {
        URL(string: address(UserDefaults.standard.string(forKey: "serverURL") ?? defaultServer))
            ?? URL(string: defaultServer)!
    }

    /// A typed server address as a URL the app can use. People paste "music.example.com" without a scheme, which
    /// leaves a URL with no host: every request failed as "Can't connect" (14 Oct, #23). A name gets https; localhost,
    /// an IP address or a .local name gets http, as a server on this Mac or the local network runs without TLS
    /// (certificates are issued to names). Blank is the default server.
    nonisolated static func address(_ typed: String) -> String {
        var s = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        if s.isEmpty { return defaultServer }
        if s.contains("://") { return s }
        let authority = s.prefix { $0 != "/" }
        let host = authority.hasPrefix("[") ? String(authority.prefix { $0 != "]" }.dropFirst())
                                            : String(authority.prefix { $0 != ":" })
        let local = host == "localhost" || host.hasSuffix(".local") || host.contains(":")    // IPv6
            || host.split(separator: ".").count == 4 && host.split(separator: ".").allSatisfy { UInt8($0) != nil }
        return (local ? "http://" : "https://") + s
    }

    /// The signed-in session's token (AUTH-1), set by `Account`. Every request carries it as `Authorization: Bearer …`
    /// (`perform`), except sign-up and sign-in, which make one.
    static var token: String?

    /// Called when the server answers 401 to a request sent with the token still in use: the session ended (it expired,
    /// or you signed out on another device). `Account` forgets it and shows the sign-in screen.
    static var onSignedOut: (() -> Void)?

    enum Failure: LocalizedError {
        /// detail: the server's own sentence, when it sent one ("A playlist with this name already exists")
        case http(Int, detail: String?)
        var errorDescription: String? {
            switch self {
            case .http(_, let detail?): detail
            case .http(let code, nil): "The server answered \(code)."
            }
        }
    }

    // ---- reads ----

    /// `filter`: "all" (songs, albums and artists), or one of them alone, which asks the sources for less.
    static func search(_ query: String, filter: String = "all") async throws -> SearchResponse {
        var url = baseURL.appending(path: "search")
        url.append(queryItems: [URLQueryItem(name: "q", value: query), URLQueryItem(name: "filter", value: filter)])
        return try await get(url)
    }

    /// Artists alone (`filter=artists`): Now Playing's artist name opens the best match's page.
    static func searchArtists(_ name: String) async throws -> [SearchArtist] {
        var url = baseURL.appending(path: "search")
        url.append(queryItems: [URLQueryItem(name: "q", value: name), URLQueryItem(name: "filter", value: "artists")])
        let reply: SearchResponse = try await get(url)
        return reply.artists ?? []
    }

    /// Albums alone (`filter=albums`): an album name with its artist opens the best match's page.
    static func searchAlbums(_ query: String) async throws -> [SearchAlbum] {
        var url = baseURL.appending(path: "search")
        url.append(queryItems: [URLQueryItem(name: "q", value: query), URLQueryItem(name: "filter", value: "albums")])
        let reply: SearchResponse = try await get(url)
        return reply.albums ?? []
    }

    private struct RadioRef: Encodable {
        let source: String
        let sourceID: String
        enum CodingKeys: String, CodingKey { case source; case sourceID = "source_id" }
        init(_ listing: Listing) { source = listing.source; sourceID = listing.id }
    }
    private struct RadioBody: Encodable {
        let seed: RadioRef; let exclude: [RadioRef]; let limit: Int; let left: Int
    }
    private nonisolated struct RadioReply: Decodable { let songs: [SearchSong] }

    /// `POST /radio`: songs to go on with from `seed`, leaving out `exclude` (the queue, whose artists they follow too). `left`:
    /// how many you left in a row just now, when that is why it is asked.
    static func radio(seed: Listing, exclude: [Listing], limit: Int = 20, left: Int = 0) async throws -> [SearchSong] {
        let body = RadioBody(seed: RadioRef(seed), exclude: exclude.suffix(100).map(RadioRef.init), limit: limit, left: left)
        let reply: RadioReply = try await send("POST", path: "radio", body: body)
        return reply.songs
    }

    // Home and one tap to music (24 Dec)

    static func home() async throws -> HomeShelves { try await get(baseURL.appending(path: "home")) }

    /// Famous songs you have not heard, by your artists and ones around them, the same all day.
    static func discover() async throws -> [SearchSong] { try await get(baseURL.appending(path: "discover")) }

    /// One song you love, to press play on. A 404 means there is none yet.
    static func start() async throws -> LibrarySong { try await get(baseURL.appending(path: "start")) }

    /// Songs for a mood, or for any words about one, from the playlists people named with them.
    static func mood(_ words: String) async throws -> [SearchSong] {
        try await get(baseURL.appending(path: "mood").appending(queryItems: [URLQueryItem(name: "words", value: words)]))
    }

    /// The songs you found by searching, the last first.
    static func searched() async throws -> [LibrarySong] { try await get(baseURL.appending(path: "searched")) }

    static func addSearched(_ listings: [Listing]) async throws -> UUID {
        let ref: SongRef = try await send("POST", path: "searched", body: LibraryBody(listings: listings))
        return ref.songID
    }

    /// One of them, or (nil) all.
    static func forgetSearched(_ songID: UUID?) async throws {
        try await sendNoContent("DELETE", path: songID.map { "searched/\($0.path)" } ?? "searched")
    }

    private nonisolated struct CopiesReply: Decodable { let listings: [Listing] }

    /// Other copies of the same recording than `known`, none of which plays.
    static func copies(of known: [Listing]) async throws -> [Listing] {
        let reply: CopiesReply = try await send("POST", path: "copies", body: LibraryBody(listings: known))
        return reply.listings
    }

    private struct FoundBody: Encodable { let listings: [Listing]; let jiosaavn: [String] }

    /// Which of the songs found on JioSaavn (JioSaavnLookup) are this recording; the server keeps them with the song. A
    /// server older than this looks on every source instead: only JioSaavn's are taken.
    static func copies(of known: [Listing], onJioSaavn ids: [String]) async throws -> [Listing] {
        let reply: CopiesReply = try await send("POST", path: "copies", body: FoundBody(listings: known, jiosaavn: ids))
        return reply.listings.filter { $0.source == "jiosaavn" }
    }

    private struct TranslateBody: Encodable { let title: String; let artists: [String]; let lines: [String]; let target: String }
    nonisolated struct Translation: Decodable, Sendable { let lines: [String]; let same: Bool }

    /// Each lyric line in `target` ("" where there is nothing to show), and whether they are in that language already.
    static func translate(_ lines: [String], of track: Track, to target: String) async throws -> Translation {
        try await send("POST", path: "translate",
                       body: TranslateBody(title: track.title, artists: track.artists, lines: lines, target: target))
    }

    static func album(_ ref: AlbumRef) async throws -> AlbumDetail {
        try await get(baseURL.appending(path: "album").appending(path: ref.source).appending(path: ref.id))
    }

    static func artist(_ ref: ArtistRef) async throws -> ArtistDetail {
        try await get(baseURL.appending(path: "artist").appending(path: ref.source).appending(path: ref.id))
    }

    private struct PinBody: Encodable {
        let source: String
        let sourceID: String
        enum CodingKeys: String, CodingKey { case source; case sourceID = "source_id" }
    }

    /// `POST /albums/pin`: the album copied into your playlists as a pinned album (409 when it already is).
    static func pinAlbum(_ ref: AlbumRef) async throws -> PlaylistSummary {
        try await send("POST", path: "albums/pin", body: PinBody(source: ref.source, sourceID: ref.id))
    }

    static func liked() async throws -> [LibrarySong] { try await get(baseURL.appending(path: "liked")) }
    /// 200 songs, the most the server gives (its default is 50: a day or two of listening).
    static func recent(limit: Int = 200) async throws -> [LibrarySong] {
        try await get(baseURL.appending(path: "recent").appending(queryItems: [URLQueryItem(name: "limit", value: "\(limit)")]))
    }

    /// True only for a 200 within 3 s: any answer at all used to count (another program on the port answering 404
    /// read as "the server is running"), and a server that hung was waited on for URLSession's default 60 s.
    static func health() async -> Bool {
        let request = URLRequest(url: baseURL.appending(path: "health"), timeoutInterval: 3)
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    /// The server's address for a copy: it answers with a redirect to the audio file (see `audioURL`, which asks it).
    /// `fresh`: skip the server's cache (sent only after this listing's cached URL failed to play).
    static func playURL(_ listing: Listing, fresh: Bool = false) -> URL {
        var base = baseURL
        #if DEBUG
        // self-tests: songs through a local proxy that holds each /play (a slow connection, NN_SELFTEST_SLOWPLAY)
        if let port = ProcessInfo.processInfo.environment["NN_SLOW_PLAY_PORT"], let slow = URL(string: "http://127.0.0.1:\(port)") { base = slow }
        #endif
        let url = base.appending(path: "play").appending(path: listing.source).appending(path: listing.id)
        return fresh ? url.appending(queryItems: [URLQueryItem(name: "serve_fresh", value: "true")]) : url
    }

    /// Tell the server a listing's URL failed: it fetches a fresh one into its cache. The redirect is not followed,
    /// so no audio is downloaded. Returns the server's answer (307 = a fresh URL is ready, 404, 502 + its detail),
    /// so the player can say why a copy failed; nil when the server did not answer.
    @discardableResult
    static func refresh(_ listing: Listing) async -> (status: Int, detail: String?)? {
        guard let (data, response) = try? await perform(URLRequest(url: playURL(listing, fresh: true)), on: noRedirect),
              let http = response as? HTTPURLResponse else { return nil }
        return (http.statusCode, detail(data))
    }

    /// The audio's own address, for AVPlayer and for downloads. /play needs the token; the player is never given it: an
    /// HTTP stack that follows the redirect may carry `Authorization` on to the audio host (YouTube, JioSaavn). So the
    /// app asks /play itself, does not follow the redirect, and hands over the `Location` (handoff 3.2, 8 Oct). The same
    /// two requests as before: AVPlayer following the redirect was two already.
    ///
    /// A YouTube copy is looked up by this Mac first (YouTubeLookup: the link then belongs to this Mac's IP, so a server
    /// on the web still plays it); the server's /play is the fallback, as it was for every copy before (8 Oct).
    static func audioURL(_ listing: Listing, fresh: Bool = false) async throws -> URL {
        // YouTube links are looked up by this Mac: a link plays only for the IP that asked for it. The server's own
        // lookup is a fallback only when the server runs on this Mac (same IP); from a hosted server it would not play
        if Listing.isYouTube(listing.source) {
            do {
                return try await YouTubeLookup.shared.audioURL(videoID: listing.id, fresh: fresh)
            } catch {
                guard serverIsLocal else { throw error }
            }
        }
        let (data, response) = try await perform(URLRequest(url: playURL(listing, fresh: fresh), timeoutInterval: 20), on: noRedirect)
        let http = response as? HTTPURLResponse
        if let code = http?.statusCode, (300..<400).contains(code),
           let location = http?.value(forHTTPHeaderField: "Location"), let url = URL(string: location, relativeTo: baseURL) {
            return url.absoluteURL
        }
        throw Failure.http(http?.statusCode ?? 0, detail: detail(data))
    }

    /// The server runs on this Mac (a loopback address): links it looks up play here too.
    static var serverIsLocal: Bool {
        guard let host = baseURL.host() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    /// One listing for `POST /prefetch` (MUS-1 step 3).
    private struct PrefetchItem: Encodable {
        let source: String
        let sourceID: String
        enum CodingKeys: String, CodingKey { case source; case sourceID = "source_id" }
    }
    private struct PrefetchBody: Encodable { let listings: [PrefetchItem] }

    /// `POST /prefetch`: these listings come next. The server answers 202 at once and looks them up in the background.
    static func prefetch(_ listings: [Listing]) async throws {
        let items = listings.prefix(50).map { PrefetchItem(source: $0.source, sourceID: $0.id) }   // the server's maximum
        try await sendNoContent("POST", path: "prefetch", body: PrefetchBody(listings: Array(items)))
    }

    private struct LyricsBody: Encodable {
        let songName: String
        let artistName: String
        let songDuration: Int
        let youtubeID: String?               // nil is left out: the server's default (no YouTube copy)
        enum CodingKeys: String, CodingKey {
            case songName = "song_name", artistName = "artist_name", songDuration = "song_duration", youtubeID = "youtube_id"
        }
    }

    /// The song's lyrics (MUS-12). Always an answer when the server is reached: no lyrics is an empty `lines`.
    /// Throws only when the server cannot be asked.
    static func lyrics(for track: Track) async throws -> Lyrics {
        // every artist, joined: LRCLIB then matches the fuller record (measured 6 Oct: 50 lines vs 5 with the first
        // artist alone). YouTube Music needs a YouTube copy's id, even when another copy is the one playing.
        let youtube = track.listings.first { $0.source == "ytmusic" }?.id
        return try await send("POST", path: "lyrics", body: LyricsBody(songName: track.title, artistName: track.artistLine,
                                                                       songDuration: track.duration, youtubeID: youtube))
    }

    private struct GeniusBody: Encodable {
        let songName: String
        let artistName: String
        enum CodingKeys: String, CodingKey { case songName = "song_name", artistName = "artist_name" }
    }

    /// Genius notes (experimental; asked only with Settings › Lyrics › Genius notes on). The main artist alone: Genius
    /// files a song under one. Throws when the server or Genius cannot be asked (502).
    static func genius(for track: Track) async throws -> GeniusNotes {
        try await send("POST", path: "genius", body: GeniusBody(songName: track.title, artistName: track.artists.first ?? track.artistLine))
    }

    private static let noRedirect = URLSession(configuration: .default, delegate: StopRedirects(), delegateQueue: nil)

    // ---- writes (IDs are lazy: send the listings, the server finds or creates the song) ----

    private struct LibraryBody: Encodable { let listings: [Listing] }
    private struct EventBody: Encodable { let listings: [Listing]; let type: String; let position: Int }

    @discardableResult
    static func like(_ listings: [Listing]) async throws -> UUID {
        let ref: SongRef = try await send("POST", path: "liked", body: LibraryBody(listings: listings))
        return ref.songID
    }

    static func unlike(_ songID: UUID) async throws {
        var request = URLRequest(url: baseURL.appending(path: "liked").appending(path: songID.uuidString.lowercased()))
        request.httpMethod = "DELETE"
        let (_, response) = try await perform(request)
        try check(response, allow: [204, 404])
    }

    /// type: "play" | "skip" | "finish"; position: seconds into the song
    static func event(_ listings: [Listing], type: String, position: Int) async throws {
        let _: SongRef = try await send("POST", path: "events",
                                        body: EventBody(listings: listings, type: type, position: max(0, position)))
    }

    // ---- playlists (MUS-2) ----

    static func playlists() async throws -> [PlaylistSummary] {
        let response: PlaylistsResponse = try await get(baseURL.appending(path: "playlists"))
        return response.playlists
    }

    static func playlist(_ id: UUID) async throws -> PlaylistDetail {
        try await get(baseURL.appending(path: "playlists/\(id.path)"))
    }

    private struct NameBody: Encodable { let name: String }

    static func createPlaylist(named name: String) async throws -> PlaylistSummary {
        try await send("POST", path: "playlists", body: NameBody(name: name))
    }

    static func renamePlaylist(_ id: UUID, to name: String) async throws -> PlaylistSummary {
        try await send("PATCH", path: "playlists/\(id.path)", body: NameBody(name: name))
    }

    static func deletePlaylist(_ id: UUID) async throws {
        try await sendNoContent("DELETE", path: "playlists/\(id.path)")
    }

    @discardableResult
    /// Which of the playlists you can add to have this song. A server from before 17 Dec refuses the question.
    static func containing(_ listings: [Listing]) async throws -> [PlaylistRows] {
        try await send("POST", path: "playlists/containing", body: LibraryBody(listings: listings))
    }

    static func add(_ listings: [Listing], to playlist: UUID) async throws -> PlaylistItemRef {
        try await send("POST", path: "playlists/\(playlist.path)/items", body: LibraryBody(listings: listings))
    }

    static func remove(item: UUID, from playlist: UUID) async throws {
        try await sendNoContent("DELETE", path: "playlists/\(playlist.path)/items/\(item.path)")
    }

    /// The new neighbours: `top` above, `bottom` below; nil is the top or the bottom of the list. One row moves.
    private struct MoveBody: Encodable {
        let top: UUID?
        let bottom: UUID?
        enum CodingKeys: String, CodingKey { case top = "top_neighbour_id"; case bottom = "bottom_neighbour_id" }
        func encode(to encoder: Encoder) throws {          // nil goes out as null, like Listing's fields
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(top, forKey: .top)
            try c.encode(bottom, forKey: .bottom)
        }
    }

    static func move(item: UUID, in playlist: UUID, top: UUID?, bottom: UUID?) async throws {
        try await sendNoContent("POST", path: "playlists/\(playlist.path)/items/\(item.path)/move", body: MoveBody(top: top, bottom: bottom))
    }

    static func move(playlist: UUID, top: UUID?, bottom: UUID?) async throws {
        try await sendNoContent("POST", path: "playlists/\(playlist.path)/move", body: MoveBody(top: top, bottom: bottom))
    }

    // ---- sharing (AUTH-3): the owner shares by username, as a viewer or an editor (the same call again changes the
    // role), and makes a playlist public; a member leaves by removing themselves ----

    private struct PublicBody: Encodable { let `public`: Bool }
    private struct ShareBody: Encodable { let username: String; let role: String }

    static func setPublic(_ id: UUID, _ isPublic: Bool) async throws {
        let _: PlaylistSummary = try await send("PATCH", path: "playlists/\(id.path)", body: PublicBody(public: isPublic))
    }

    static func share(_ id: UUID, with username: String, role: String) async throws {
        try await sendNoContent("PUT", path: "playlists/\(id.path)/members", body: ShareBody(username: username, role: role))
    }

    /// `GET /playlists/{id}/members`: its owner first, then who it is shared with (for the owner and the members).
    static func members(of id: UUID) async throws -> [PlaylistMember] {
        try await get(baseURL.appending(path: "playlists/\(id.path)/members"))
    }

    static func removeMember(_ user: UUID, from id: UUID) async throws {
        try await sendNoContent("DELETE", path: "playlists/\(id.path)/members/\(user.path)")
    }

    // ---- accounts (AUTH-1). Sign-up and sign-in send no token; their 401 means "wrong username or password", not a
    // session that ended ----

    private struct Credentials: Encodable {
        let username: String
        let password: String
        let deviceName: String
        enum CodingKeys: String, CodingKey { case username, password; case deviceName = "device_name" }
    }

    static func signUp(_ username: String, _ password: String, device: String) async throws -> SessionReply {
        try await session("auth/signup", Credentials(username: username, password: password, deviceName: device))
    }

    static func signIn(_ username: String, _ password: String, device: String) async throws -> SessionReply {
        try await session("auth/signin", Credentials(username: username, password: password, deviceName: device))
    }

    private struct DeviceBody: Encodable {
        let deviceName: String
        enum CodingKeys: String, CodingKey { case deviceName = "device_name" }
    }

    /// `PATCH /auth/me/device`: renames this device (the session the token belongs to) in your list of devices.
    static func renameDevice(_ name: String) async throws {
        try await sendNoContent("PATCH", path: "auth/me/device", body: DeviceBody(deviceName: name))
    }

    private static func session(_ path: String, _ body: Credentials) async throws -> SessionReply {
        var request = URLRequest(url: baseURL.appending(path: path), timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await URLSession.shared.data(for: request)     // no token: this makes one
        try check(response, data: data)
        return try JSONDecoder().decode(SessionReply.self, from: data)
    }

    private struct RecoverBody: Encodable {
        let username: String
        let code: String
        let newPassword: String
        let deviceName: String
        enum CodingKeys: String, CodingKey {
            case username, code; case newPassword = "new_password"; case deviceName = "device_name"
        }
    }

    /// `POST /auth/recover`: uses up one recovery code, sets a new password, signs every other device out and signs
    /// this one in.
    static func recover(_ username: String, code: String, newPassword: String, device: String) async throws -> SessionReply {
        var request = URLRequest(url: baseURL.appending(path: "auth/recover"), timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(RecoverBody(username: username, code: code, newPassword: newPassword,
                                                                deviceName: device))
        let (data, response) = try await URLSession.shared.data(for: request)     // no token: this makes one
        try check(response, data: data)
        return try JSONDecoder().decode(SessionReply.self, from: data)
    }

    private nonisolated struct CodesLeft: Decodable { let left: Int }
    private struct Codes: Decodable { let codes: [String] }
    private struct PasswordBody: Encodable { let password: String }

    /// How many unused recovery codes the account has.
    static func recoveryCodesLeft() async throws -> Int {
        let reply: CodesLeft = try await get(baseURL.appending(path: "auth/recovery-codes"))
        return reply.left
    }

    /// A new set of ten recovery codes, replacing the old set. The password is asked again, so an unattended session
    /// cannot replace them. Sent without `perform`: here a 401 means a wrong password, not an ended session.
    static func newRecoveryCodes(password: String) async throws -> [String] {
        var request = URLRequest(url: baseURL.appending(path: "auth/recovery-codes"), timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONEncoder().encode(PasswordBody(password: password))
        let (data, response) = try await URLSession.shared.data(for: request)
        try check(response, data: data)
        return try JSONDecoder().decode(Codes.self, from: data).codes
    }

    /// Who the stored token belongs to: the launch check. A 401 ends the session (through `onSignedOut`).
    static func me() async throws -> AccountUser { try await get(baseURL.appending(path: "auth/me")) }

    /// Ends this device's session on the server; your other devices stay signed in.
    static func signOut() async throws { try await sendNoContent("POST", path: "auth/signout") }

    // ---- plumbing ----

    /// Every request but sign-up and sign-in goes through here: the token on it, and a 401 to that token ends the
    /// session. Only to the token still in use: an older request answering 401 after you signed in again says nothing.
    private static func perform(_ request: URLRequest, on session: URLSession = .shared) async throws -> (Data, URLResponse) {
        var request = request
        let sent = token
        if let sent { request.setValue("Bearer \(sent)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await routed(request, on: session)
        Connectivity.shared.serverAnswered()                      // it answered, whatever it said
        if (response as? HTTPURLResponse)?.statusCode == 401, let sent, sent == token { onSignedOut?() }
        return (data, response)
    }

    /// The request by the faster address when the server has one (FastRoute), by the permanent one when that fails.
    /// Requests are built on the permanent address (`baseURL`), so share links and Settings never show the other.
    private static func routed(_ request: URLRequest, on session: URLSession) async throws -> (Data, URLResponse) {
        let base = baseURL
        guard let url = request.url, let fast = await FastRoute.shared.current(for: base),
              let quick = FastRoute.swap(url, from: base, to: fast) else { return try await session.data(for: request) }
        var copy = request
        copy.url = quick
        do {
            let (data, response) = try await session.data(for: copy)
            guard FastRoute.tunnelGone(response) else { return (data, response) }
            await FastRoute.shared.drop(fast)
        } catch let error as URLError where error.code != .cancelled {
            await FastRoute.shared.drop(fast)
            guard FastRoute.safeToRepeat(request, after: error) else { throw error }
        }
        return try await session.data(for: request)
    }

    static func get<T: Decodable & Sendable>(_ url: URL) async throws -> T {
        let (data, response) = try await perform(URLRequest(url: url))
        try check(response, data: data)
        return try await decoded(T.self, from: data)
    }

    /// A reply, decoded off the main thread: the library is a few hundred songs with all their copies, and this app's code
    /// runs on the main thread by default (SWIFT_DEFAULT_ACTOR_ISOLATION), where the window draws (#12).
    private nonisolated static func decoded<T: Decodable & Sendable>(_ type: T.Type, from data: Data) async throws -> T {
        try await Task.detached(priority: .userInitiated) { try JSONDecoder().decode(T.self, from: data) }.value
    }

    /// For 204 answers: nothing to decode.
    static func sendNoContent(_ method: String, path: String) async throws {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = method
        let (data, response) = try await perform(request)
        try check(response, data: data)
    }

    static func sendNoContent<B: Encodable>(_ method: String, path: String, body: B) async throws {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await perform(request)
        try check(response, data: data)
    }

    /// A PUT of a file (your picture): the bytes as they are, answered with JSON.
    static func putBytes<T: Decodable & Sendable>(_ path: String, bytes: Data, contentType: String) async throws -> T {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = "PUT"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = bytes
        let (data, response) = try await perform(request)
        try check(response, data: data)
        return try await decoded(T.self, from: data)
    }

    /// A GET whose answer is a file (a friend's picture): its bytes, or nil for any other answer or no answer.
    static func getBytes(_ url: URL) async -> Data? {
        guard let (data, response) = try? await perform(URLRequest(url: url)),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }

    /// A POST with no body that answers JSON.
    static func post<T: Decodable & Sendable>(_ path: String) async throws -> T {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = "POST"
        let (data, response) = try await perform(request)
        try check(response, data: data)
        return try await decoded(T.self, from: data)
    }

    static func send<B: Encodable, T: Decodable & Sendable>(_ method: String, path: String, body: B) async throws -> T {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await perform(request)
        try check(response, data: data)
        return try await decoded(T.self, from: data)
    }

    /// Throws for a status outside `allow`, carrying the server's `detail` sentence when there is one.
    private static func check(_ response: URLResponse, data: Data? = nil, allow: Set<Int> = Set(200..<300)) throws {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard allow.contains(code) else { throw Failure.http(code, detail: data.flatMap(detail)) }
    }

    /// The server's own words, written to be shown. A 422 lists what was wrong with each field instead:
    /// `[{"loc": ["body", "password"], "msg": "String should have at least 8 characters"}]` →
    /// "Password should have at least 8 characters" (it was no sentence at all before accounts, 8 Oct).
    static func detail(_ data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let sentence = json["detail"] as? String { return sentence }
        guard let first = (json["detail"] as? [[String: Any]])?.first, let message = first["msg"] as? String else { return nil }
        let field = ((first["loc"] as? [Any])?.last as? String).map { $0.replacingOccurrences(of: "_", with: " ") } ?? ""
        guard let initial = field.first else { return message }
        let name = initial.uppercased() + field.dropFirst()
        return message.hasPrefix("String should") ? "\(name) \(message.dropFirst("String ".count))" : "\(name): \(message)"
    }
}

private extension UUID {
    /// How ids go in URLs: lowercase, as the server prints them.
    var path: String { uuidString.lowercased() }
}

/// Makes a URLSession stop at a redirect instead of following it (used by `API.refresh`).
/// Top-level and callback-style: a nested class with an `async` version of this method crashed the Swift 6.4 compiler.
nonisolated final class StopRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
