import Foundation
import ImageIO
import Observation
import SwiftUI
import UniformTypeIdentifiers

// Friends' activity, display pictures and the sharing switch (19 Dec 2026). The same words and rules as the Flutter app's
// core/social.dart and core/avatar_image.dart. Shared by the Mac and the iPhone.

// MARK: - Models (GET /friends/activity, /profile)

/// What a friend is playing, or last played: `live` while their song is still playing.
nonisolated struct FriendActivity: Codable, Hashable, Identifiable, Sendable {
    let userID: UUID
    let username: String
    let avatarVersion: Int?
    let song: LibrarySong
    let at: String                       // ISO 8601: when they started it
    let live: Bool
    var id: UUID { userID }
    enum CodingKeys: String, CodingKey { case username, song, at, live; case userID = "user_id"; case avatarVersion = "avatar_version" }

    nonisolated static func == (a: FriendActivity, b: FriendActivity) -> Bool {
        a.userID == b.userID && a.username == b.username && a.avatarVersion == b.avatarVersion && a.song.id == b.song.id
            && a.at == b.at && a.live == b.live
    }
    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(userID); hasher.combine(song.id); hasher.combine(at) }
}

/// You, as your friends see you.
nonisolated struct MyProfile: Codable, Hashable, Sendable {
    var avatarVersion: Int?              // the picture's version, which is in its address; nil: none
    var shareActivity: Bool              // friends see what you play
    enum CodingKeys: String, CodingKey { case avatarVersion = "avatar_version"; case shareActivity = "share_activity" }
}

/// How long ago `iso` was, in the words a person uses: "just now", "5 min ago", "3 h ago", "yesterday", "4 days ago", then
/// the date. "" when it cannot be read.
nonisolated func agoText(_ iso: String, now: Date = .now) -> String {
    guard let then = (try? Date(iso, strategy: .iso8601)) ?? (try? Date(String(iso.prefix(19)) + "Z", strategy: .iso8601)) else { return "" }
    let seconds = now.timeIntervalSince(then)
    switch seconds {
    case ..<60: return "just now"
    case ..<3600: return "\(Int(seconds / 60)) min ago"
    case ..<86_400: return "\(Int(seconds / 3600)) h ago"
    case ..<172_800: return "yesterday"
    case ..<604_800: return "\(Int(seconds / 86_400)) days ago"
    default: return then.formatted(date: .abbreviated, time: .omitted)
    }
}

// MARK: - API

extension API {
    private struct Sharing: Encodable { let shareActivity: Bool; enum CodingKeys: String, CodingKey { case shareActivity = "share_activity" } }

    static func friendActivity() async throws -> [FriendActivity] { try await get(baseURL.appending(path: "friends/activity")) }
    static func myProfile() async throws -> MyProfile { try await get(baseURL.appending(path: "profile")) }
    static func setShareActivity(_ share: Bool) async throws -> MyProfile {
        try await send("PATCH", path: "profile", body: Sharing(shareActivity: share))
    }
    static func removeAvatar() async throws { try await sendNoContent("DELETE", path: "profile/avatar") }

    /// Your picture: `bytes` are a JPEG or PNG, as made by `AvatarMaker`. Answers the profile with its new version.
    static func setAvatar(_ bytes: Data, contentType: String) async throws -> MyProfile {
        try await putBytes("profile/avatar", bytes: bytes, contentType: contentType)
    }

    /// A person's picture at a version: nil when it cannot be had (not a friend, taken down, no connection).
    static func avatarData(_ id: UUID, version: Int) async -> Data? {
        var url = baseURL.appending(path: "avatars/\(id.uuidString.lowercased())")
        url.append(queryItems: [URLQueryItem(name: "v", value: "\(version)")])
        return await getBytes(url)
    }
}

// MARK: - Pictures

/// Pictures of people, fetched once each and kept in memory. A picture's address carries its version, so a changed picture is
/// a different entry and an old one is let go; the server sends them to the person and their friends only. Several places
/// asking for the same picture at once make one request. A failure is not kept: the next ask tries again.
@MainActor
final class AvatarImages {
    static let shared = AvatarImages(keep: 80)

    private let held = NSCache<NSString, CGImageBox>()
    private var fetching: [String: Task<CGImage?, Never>] = [:]
    /// How many requests have gone out (for tests).
    private(set) var requests = 0

    init(keep: Int) { held.countLimit = keep }

    /// The picture decoded at `pixels` on its long side, or nil.
    func image(_ id: UUID, version: Int, pixels: Int) async -> CGImage? {
        let key = "\(id.uuidString):\(version):\(pixels)"
        if let have = held.object(forKey: key as NSString) { return have.image }
        if let task = fetching[key] { return await task.value }
        requests += 1
        let task = Task<CGImage?, Never> {
            guard let data = await API.avatarData(id, version: version) else { return nil }
            return await Task.detached(priority: .utility) { AvatarMaker.decode(data, maxPixels: pixels) }.value
        }
        fetching[key] = task
        let image = await task.value
        fetching[key] = nil
        if let image { held.setObject(CGImageBox(image), forKey: key as NSString) }
        return image
    }

    func forget() { held.removeAllObjects() }
}

final class CGImageBox { let image: CGImage; init(_ image: CGImage) { self.image = image } }

/// Makes a chosen photo into a display picture, and reads one for drawing. ImageIO reads only as much of a big photo as
/// the small size needs, so a 12-megapixel photo is never held whole.
nonisolated enum AvatarMaker {
    /// The side of a picture, in pixels: sharp at 96 pt on a 2x screen. As a JPEG it is 10 to 25 KB (the server takes 150).
    static let side = 192

    /// `source` (a JPEG, PNG, HEIC, … as chosen) cut to its middle square, `side` pixels, as JPEG bytes; nil when it is not a
    /// picture. The photo's turn (EXIF orientation) is applied, and none of what a photo carries besides its pixels is kept.
    static func squareJPEG(from source: Data, side: Int = AvatarMaker.side) -> Data? {
        guard let src = CGImageSourceCreateWithData(source as CFData, nil),
              let size = pixelSize(src), size.width > 0, size.height > 0 else { return nil }
        // shrink so the short side is `side`: the long side is then cut to the middle
        let scale = Double(side) / Double(min(size.width, size.height))
        let longest = Int((Double(max(size.width, size.height)) * scale).rounded(.up))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,        // the camera's turn
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(side, longest),
        ]
        guard let small = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return nil }
        let s = min(small.width, small.height)
        let crop = CGRect(x: (small.width - s) / 2, y: (small.height - s) / 2, width: s, height: s)
        guard let square = small.cropping(to: crop) else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, square, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    /// A picture decoded at most `maxPixels` on its long side.
    static func decode(_ data: Data, maxPixels: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
    }

    private static func pixelSize(_ src: CGImageSource) -> (width: Int, height: Int)? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (w, h)
    }
}

/// A person's picture in a circle, drawn over whatever is under it (their initial) once it arrives. Nothing shows when the
/// picture cannot be had, so the initial underneath stays.
struct AvatarPhoto: View {
    let userID: UUID
    let version: Int
    let size: CGFloat
    @Environment(\.displayScale) private var scale
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image { Image(decorative: image, scale: 1).resizable().scaledToFill() } else { Color.clear }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .task(id: "\(userID)-\(version)") {
            image = await AvatarImages.shared.image(userID, version: version, pixels: Int((size * scale).rounded(.up)))
        }
    }
}
