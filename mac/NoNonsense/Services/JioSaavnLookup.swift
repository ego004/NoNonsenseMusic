import Foundation

/// Songs looked for on JioSaavn by this device, not by the server. JioSaavn shows each country its own songs: asked from a
/// server abroad it had 1 of 40 YouTube-only songs, asked from inside the country 20 of the same 40. It gives any of them by
/// id, so the server reads what is found here, says which is the song, and keeps it (`POST /copies`).
///
/// A JioSaavn copy is the better one to have: 320 kbps for YouTube's 129, and YouTube cuts songs off after their first
/// seconds in some launches (AudioDownload.ended). One request a song, about 14 KB; nothing is kept on this device.
nonisolated enum JioSaavnLookup {
    private static let session = URLSession(configuration: .ephemeral)
    private struct Reply: Decodable { let results: [Row] }
    private struct Row: Decodable { let id: String }

    /// The ids of the songs a search for this one finds, best first. The whole title and the first artist: shorter titles
    /// found no more (35 of 60 each way, 29 Dec).
    static func ids(title: String, artist: String?) async throws -> [String] {
        var address = URLComponents(string: "https://www.jiosaavn.com/api.php")!
        address.queryItems = [("__call", "search.getResults"), ("p", "1"), ("n", "10"), ("_format", "json"), ("_marker", "0"),
                              ("api_version", "4"), ("ctx", "web6dot0"), ("q", [title, artist ?? ""].joined(separator: " "))]
            .map { URLQueryItem(name: $0.0, value: $0.1) }
        let (data, _) = try await session.data(for: URLRequest(url: address.url!, timeoutInterval: 6))
        return try JSONDecoder().decode(Reply.self, from: data).results.map(\.id)
    }
}
