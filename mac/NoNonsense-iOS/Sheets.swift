import SwiftUI

// How every sheet on the iPhone looks and closes.

extension View {
    /// Every sheet you look at closes the same way: ✕ at its top right, where Apple's are. What a sheet can do sits beside
    /// what it is about, not in the bar.
    func sheetCloses(_ close: @escaping () -> Void) -> some View {
        toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if #available(iOS 26, *) {
                    Button(role: .close, action: close)
                } else {
                    Button("Close", systemImage: "xmark", action: close)
                }
            }
        }
    }

    /// A sheet with a list in it: half height, or full when pulled up. Solid: over Now Playing, a half-height sheet's glass
    /// let the play button and the cover's colours through the words (29 Dec).
    func listSheet() -> some View {
        presentationDetents([.medium, .large]).presentationBackground(Color(.systemGroupedBackground))
    }

    /// What scrolls here fades out at the bottom edge instead of being cut through the middle of a line, and its last line
    /// stops above the fade. For the list or scroll view itself, inside the sheet.
    func fadesAtBottom(_ fades: Bool = true) -> some View {
        let height: CGFloat = fades ? 64 : 0
        return contentMargins(.bottom, height, for: .scrollContent)
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .clear, location: 0.8)],
                                   startPoint: .top, endPoint: .bottom).frame(height: height)
                }
                .ignoresSafeArea()
            }
    }
}

/// A sheet of text. Short, it is only as tall as its text; longer than half the screen, it opens at half with the text
/// fading out at the bottom, and pulls up to full height.
struct ReadingSheet<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    @Environment(\.dismiss) private var dismiss
    @State private var half: CGFloat?          // how tall the sheet first is: half the screen
    @State private var needed: CGFloat?        // how tall the text is, with the bar above it

    var body: some View {
        let fitted = needed.flatMap { needed in half.flatMap { needed <= $0 ? needed : nil } }
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
            }
            .scrollBounceBehavior(.basedOnSize)
            .fadesAtBottom(fitted == nil)
            // the text and the bar, without the room left for the fade: that is only there when the text does not fit
            .onScrollGeometryChange(for: [CGFloat].self) {
                [$0.contentSize.height + $0.contentInsets.top, $0.containerSize.height]
            } action: { _, now in
                if half == nil { half = now[1] }
                needed = now[0]
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .sheetCloses { dismiss() }
        }
        .foregroundStyle(Color(.label))              // not the lyrics' white: this sheet's background is light
        .presentationDetents(fitted.map { [.height($0)] } ?? [.medium, .large])
        .presentationBackground(Color(.systemBackground))
    }
}
