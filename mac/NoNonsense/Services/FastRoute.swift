import Foundation

/// A faster way to the same server (16 Dec). A hosted server's permanent address can go the long way round (the
/// provider's proxy abroad: 425 ms a request from India), while its Cloudflare quick tunnel is near (80 ms, and it
/// compresses replies) but changes its name at every restart. So the permanent address says what the tunnel is called
/// now (`GET /fast-address`), and requests go there. Only the transport: what Settings shows, what a share link says
/// and what is saved stay the permanent address. A server with no `/fast-address` is used as before.
///
/// Trust: the answer comes over TLS from the server that already receives your session token, only a
/// `*.trycloudflare.com` address is accepted, and it is never written to disk.
actor FastRoute {
    typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static let shared = FastRoute(fetch: { try await URLSession.shared.data(for: $0) })

    /// How long "this server has none" (or did not answer) stands before it is asked again.
    private static let askAgainAfter: TimeInterval = 600

    private let fetch: Fetch
    private var base: URL?                      // the server the rest of this belongs to
    private var fast: URL?
    private var asking: Task<Void, Never>?
    private var askedAt: Date?

    init(fetch: @escaping Fetch) { self.fetch = fetch }

    /// The faster address for `base`, if it is known by now. It never waits: the first requests after launch go by the
    /// permanent address, no slower than before, while this is asked for (1.4 to 2.2 s from India, 16 Dec).
    func current(for base: URL) -> URL? {
        guard Self.eligible(base) else { return nil }
        if base != self.base {
            self.base = base
            (fast, asking, askedAt) = (nil, nil, nil)
        }
        if fast == nil, asking == nil, askedAt.map({ Date.now.timeIntervalSince($0) >= Self.askAgainAfter }) ?? true {
            askedAt = .now
            asking = Task { [fetch] in found(await Self.ask(base, fetch), for: base) }
        }
        return fast
    }

    private func found(_ address: URL?, for base: URL) {
        guard base == self.base else { return }          // the server was changed while it was being asked
        (fast, asking) = (address, nil)
    }

    /// Tests: what has been asked for has been answered.
    func settled() async { await asking?.value }

    /// `address` stopped working: ask again at the next request.
    func drop(_ address: URL) {
        if fast == address { (fast, askedAt) = (nil, nil) }
    }

    private static func ask(_ base: URL, _ fetch: Fetch) async -> URL? {
        guard let (data, response) = try? await fetch(URLRequest(url: base.appending(path: "fast-address"), timeoutInterval: 2.5)),
              (response as? HTTPURLResponse)?.statusCode == 200, let address = accept(data),
              // it must answer from here: a network can block the tunnel's domain, and an old name answers nothing
              let (_, health) = try? await fetch(URLRequest(url: address.appending(path: "health"), timeoutInterval: 2.5)),
              (health as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return address
    }

    /// A hosted server over https. Not this Mac or the local network (nothing is nearer), and not a tunnel itself.
    nonisolated static func eligible(_ base: URL) -> Bool {
        guard base.scheme == "https", let host = base.host()?.lowercased() else { return false }
        let local = host == "localhost" || host.hasSuffix(".local") || host.contains(":")
            || host.split(separator: ".").count == 4 && host.split(separator: ".").allSatisfy { UInt8($0) != nil }
        return !local && !host.hasSuffix(".trycloudflare.com")
    }

    /// `{"url": "https://<name>.trycloudflare.com"}`, and nothing but that shape of address.
    nonisolated static func accept(_ data: Data) -> URL? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let text = json["url"] as? String,
              let parts = URLComponents(string: text), parts.scheme == "https", let host = parts.host,
              host.wholeMatch(of: /[a-z0-9-]+\.trycloudflare\.com/) != nil,
              parts.user == nil, parts.password == nil, parts.port == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else { return nil }
        return URL(string: "https://\(host)")
    }

    /// `url` (on `base`) as the same request on `fast`; nil for an address that is not on `base`.
    nonisolated static func swap(_ url: URL, from base: URL, to fast: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true), parts.scheme == base.scheme,
              parts.host?.lowercased() == base.host()?.lowercased(), parts.port == base.port,
              let target = URLComponents(url: fast, resolvingAgainstBaseURL: true) else { return nil }
        // the tunnel serves the server's root: a path the permanent address adds in front is not part of it
        var prefix = base.path(percentEncoded: true)
        while prefix.hasSuffix("/") { prefix.removeLast() }
        if !prefix.isEmpty {
            guard parts.percentEncodedPath.hasPrefix(prefix + "/") else { return nil }
            parts.percentEncodedPath.removeFirst(prefix.count)
        }
        (parts.scheme, parts.host, parts.port) = (target.scheme, target.host, target.port)
        return parts.url
    }

    /// Cloudflare answering for a tunnel that is not there: the request never reached the server. Not 502, which the
    /// server itself sends when a source fails.
    nonisolated static func tunnelGone(_ response: URLResponse) -> Bool {
        [521, 522, 523, 530].contains((response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    /// May the request go again by the permanent address? A read always; anything else only when it never left.
    nonisolated static func safeToRepeat(_ request: URLRequest, after error: URLError) -> Bool {
        if ["GET", "HEAD"].contains(request.httpMethod ?? "GET") { return true }
        return [.cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .secureConnectionFailed].contains(error.code)
    }
}
