import SwiftUI

/// What the player or the library has to say ("Couldn't play “…”", "Added to Gym", "Couldn't add to “Gym”: …"), as a glass
/// capsule above the player bar for a few seconds: the Mac shows the same two messages in the same place. Without it
/// every failure on the iPhone was silent (29 Oct audit).
struct MessageLine: View {
    @Environment(Player.self) private var player
    @Environment(LibraryStore.self) private var library
    /// The edge it comes from, and how far inside it floats: above the tab bar and the player; on Now Playing from the top,
    /// as its buttons are at the bottom (it lay over Lyrics, Jam and AirPlay for its six seconds, 29 Dec).
    var edge = Edge.bottom
    var inset: CGFloat = 150

    var body: some View {
        let problem = player.errorMessage
        let message = problem ?? library.message
        ZStack {
            if let message {
                Label(message, systemImage: problem != nil ? "exclamationmark.triangle.fill" : library.messageSymbol)
                    .font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.leading)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .compatGlass(in: Capsule())
                    .padding(.horizontal, 20)
                    .padding(edge == .top ? .top : .bottom, inset)
                    .transition(.move(edge: edge).combined(with: .opacity))
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edge == .top ? .top : .bottom)
        .allowsHitTesting(false)
        .animation(.snappy(duration: 0.3), value: message)
    }
}
