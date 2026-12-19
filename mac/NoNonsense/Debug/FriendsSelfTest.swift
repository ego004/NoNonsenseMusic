#if DEBUG
import AppKit
import Darwin
import ImageIO
import UniformTypeIdentifiers

/// With `NN_SELFTEST_FRIENDS=1` (own test server): a friend request from the app, accepted by a second account over
/// plain HTTP, arrives in the app through the notifications socket (no refresh); the Friends screen shows; removing the
/// friend empties the list; and with the socket open and nothing playing, the app uses (almost) no CPU.
extension SelfTest {
    private static var startedFriends = false

    static func runFriendsCheckIfAsked(account: Account) {
        guard ProcessInfo.processInfo.environment["NN_SELFTEST_FRIENDS"] != nil, !startedFriends else { return }
        startedFriends = true
        Task { @MainActor in
            var failures = 0
            @MainActor func check(_ rule: String, _ ok: Bool, _ got: String = "") {
                if !ok { failures += 1 }
                report("friends \(ok ? "PASS" : "FAIL") \(rule)\(ok || got.isEmpty ? "" : " (got \(got))")")
            }
            @MainActor func until(_ seconds: Double, _ done: () -> Bool) async -> Bool {
                for _ in 0..<Int(seconds * 10) where !done() { try? await Task.sleep(for: .milliseconds(100)) }
                return done()
            }
            try? await Task.sleep(for: .seconds(3))
            guard await onOwnTestServer(), let me = account.user else {
                report("friends: this app's own test server and a test account needed"); NSApp.terminate(nil); return
            }
            let social = Social.shared
            let otherName = "test-" + String(UInt32.random(in: 0 ... .max), radix: 16)
            guard let other = try? await API.signUp(otherName, testPassword, device: "self-test") else {
                check("sign up a second account", false); NSApp.terminate(nil); return
            }

            check("Add Friend sends a request", await social.addFriend(otherName) == nil)
            check("…shown under Sent", social.outgoing.contains { $0.username == otherName })
            check("a username nobody has is refused with the server's reason", await social.addFriend("test-nobody-has-this-name") != nil)

            // the other account accepts, outside the app: the app hears it on its socket
            let body = try? JSONEncoder().encode(["username": me.username, "action": "accept"])
            let status = await raw("POST", "friends/respond", token: other.token, body: body).status
            check("(the second account accepts)", status == 204, "\(status)")
            check("the acceptance arrives live, as a notification", await until(5) {
                social.notifications.contains { $0.type == "friend_accepted" && $0.from == otherName } && social.unread > 0
            }, "\(social.notifications.map(\.type))")
            check("…and they are a friend", await until(3) { social.friends.contains { $0.username == otherName } })

            // your profile: loaded, the switch, and a picture made from a photo, sent, fetched by a friend, taken down
            let loaded = await until(5) { social.profile != nil }
            check("your profile loads: no picture yet, friends see what you play",
                  loaded && social.profile?.avatarVersion == nil && social.profile?.shareActivity == true, "\(String(describing: social.profile))")
            let turnedOff = await social.setShareActivity(false)
            let offOnServer = (try? await API.myProfile())?.shareActivity
            check("the switch moves at once and the server follows", turnedOff == nil && social.profile?.shareActivity == false && offOnServer == false)
            let turnedOn = await social.setShareActivity(true)
            let onOnServer = (try? await API.myProfile())?.shareActivity
            check("…and back on", turnedOn == nil && onOnServer == true)

            let photo: Data? = {
                let w = 1200, h = 800
                guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
                ctx.setFillColor(CGColor(red: 0.8, green: 0.2, blue: 0.2, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w / 2, height: h))
                ctx.setFillColor(CGColor(red: 0.2, green: 0.2, blue: 0.8, alpha: 1)); ctx.fill(CGRect(x: w / 2, y: 0, width: w / 2, height: h))
                guard let image = ctx.makeImage() else { return nil }
                let out = NSMutableData()
                guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
                CGImageDestinationAddImage(dest, image, nil)
                return CGImageDestinationFinalize(dest) ? out as Data : nil
            }()
            let made = photo.flatMap { AvatarMaker.squareJPEG(from: $0) }
            check("a 1200 x 800 photo is made into a small square JPEG", made.map { $0.count > 0 && $0.count < 150_000 && $0.starts(with: [0xFF, 0xD8]) } ?? false, "\(made?.count ?? -1)")
            let refusal = await made.asyncMap { await social.setPicture($0) }
            check("the picture is accepted and has a version", refusal == .some(nil) && social.profile?.avatarVersion == 1,
                  "\(String(describing: refusal)) \(String(describing: social.profile))")
            let friendFetch = await raw("GET", "avatars/\(me.id.uuidString.lowercased())", token: other.token)
            check("a friend can fetch it", friendFetch.status == 200 && friendFetch.body.starts(with: [0xFF, 0xD8]), "\(friendFetch.status)")
            let seen = await AvatarImages.shared.image(me.id, version: 1, pixels: 64)
            check("…and it decodes at the size it is drawn", seen?.width == 64 && seen?.height == 64, "\(seen?.width ?? -1)")
            let removal = await social.removePicture()
            let afterRemoval = await raw("GET", "avatars/\(me.id.uuidString.lowercased())", token: other.token)
            check("Remove Photo: your initial shows again, and the picture is gone for friends",
                  removal == nil && social.profile?.avatarVersion == nil && afterRemoval.status == 404, "\(afterRemoval.status)")

            NotificationCenter.default.post(name: .selfTestOpen, object: Destination.section(.friends))
            check("the Friends screen shows", await until(5) { frames["friends.page"] != nil })
            snap("friends")

            await social.markAllRead()
            let serverUnread = (try? await API.notifications())?.unreadCount
            check("Mark read: no unread left", social.unread == 0 && serverUnread == 0, "\(serverUnread ?? -1)")

            // idle, socket open: CPU over 10 s
            func cpuSeconds() -> Double {
                var usage = rusage()
                getrusage(RUSAGE_SELF, &usage)
                return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
            }
            try? await Task.sleep(for: .seconds(2))
            let before = cpuSeconds()
            try? await Task.sleep(for: .seconds(10))
            let percent = (cpuSeconds() - before) / 10 * 100
            check("idle with the socket open: under 1% CPU (Debug build)", percent < 1, String(format: "%.2f%%", percent))
            report(String(format: "friends: idle CPU %.2f%%", percent))

            if let friend = social.friends.first(where: { $0.username == otherName }) { await social.remove(friend) }
            check("Remove Friend: gone", !social.friends.contains { $0.username == otherName })

            report("friends: \(failures == 0 ? "all checks pass" : "\(failures) FAILED")")
            NSApp.terminate(nil)
        }
    }
}
private extension Optional {
    /// `transform` of the wrapped value, awaited; nil for nil.
    func asyncMap<T>(_ transform: (Wrapped) async -> T) async -> T? {
        guard let value = self else { return nil }
        return await transform(value)
    }
}
#endif
