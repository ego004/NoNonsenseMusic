import SwiftUI

/// The window's layout (Settings › Appearance › Look). Classic is the Mac app as it was until 0.2.4, in the manner of
/// Apple's own apps: the places in the sidebar as plain rows (Search among them), Home as a large title over shelves,
/// pages titled without a label above, ⌘K going to Search, Jam an icon. New is the 0.3 redesign, as in the Windows
/// app: pictures in the sidebar, a greeting over Now Playing and Up Next on Home, the command bar in the toolbar.
enum AppLook: String, CaseIterable, Identifiable {
    case classic, new
    static let key = "look"
    static let standard = AppLook.classic
    var id: String { rawValue }
    var label: String { self == .classic ? "Classic" : "New" }
}

/// Parts of the window you can turn off (Settings › Appearance › Show), all on by default: the look as built. Views read
/// `@AppStorage(Shown.x.key)` with `Shown.x.on`.
enum Shown: String, CaseIterable, Identifiable {
    case greeting, nowPlayingCard, upNextCard, jumpBackIn, homeLibrary, homeLiked, songSource, trackNumbers, jamButton, sidebarLogo

    var id: String { rawValue }
    var key: String { "show." + rawValue }
    var on: Bool { true }

    var label: String {
        switch self {
        case .greeting: "Greeting"
        case .nowPlayingCard: "Now Playing"
        case .upNextCard: "Up Next beside it"
        case .jumpBackIn: "Jump Back In"
        case .homeLibrary: "Your Library"
        case .homeLiked: "Liked Songs"
        case .songSource: "Where each song plays from"
        case .trackNumbers: "Track numbers on albums"
        case .jamButton: "Jam in the toolbar"
        case .sidebarLogo: "Logo in the sidebar"
        }
    }

    /// The groups Settings shows them in.
    static let groups: [(String, [Shown])] = [
        ("Home", [.greeting, .nowPlayingCard, .upNextCard, .jumpBackIn, .homeLibrary, .homeLiked]),
        ("Lists", [.songSource, .trackNumbers]),
        ("Window", [.jamButton, .sidebarLogo]),
    ]
}

/// The look's defaults, in one place: the window and Settings must agree on them.
enum Look {
    static let windowOpacity = 0.5      // half see-through
    /// The most see-through the window gets. At 0 only the blur was left behind the text, and a video call
    /// behind the window showed through enough to make the app unreadable (5 Oct).
    static let minWindowOpacity = 0.3
    static let artStrength = 0.7        // how strongly the cover colours the window
    static let windowBlur = 0.85        // 0 = clear (the desktop sharp), 1 = frosted
    static let cardSize: CGFloat = 148  // covers on Home and in shelves (Settings › Appearance › Card size)
    static let textScale: CGFloat = 1   // the Mac's own text sizes (Settings › Appearance › Text size)
    /// Off: a still background in the playing cover's colours. Moving costs CPU on every frame (see Settings).
    static let animateBackdrop = false
    /// Seconds a lyric line change takes, the fade and the scroll together (Settings › Lyrics). 0.5 felt quick (7 Oct)
    static let lyricsMotion = 0.9
    /// Off: covers on Home show ▶ on hover, nothing more. On: they tilt toward the pointer with a light (it redraws the
    /// window as the pointer moves over a cover)
    static let coverTilt = false
    /// On: a soft highlight under the pointer and a small press on the app's plain buttons (Settings › Appearance)
    static let buttonFeedback = true
    /// On: three moving bars on the playing song (Settings › Appearance). Core Animation bars: no measurable cost in the
    /// app or WindowServer (7 Oct). Off: a still speaker.
    static let animatedSpeaker = true

    // Settings › Appearance › Surfaces: each part's blur and fill. The sidebar and the bar start at 0 / 0: exactly
    // the look they had before these settings (the system's glass alone).
    static let sidebarBlur = 0.0
    static let sidebarSolid = 0.0
    static let barBlur = 0.9            // used when the bar is Frosted instead of Liquid Glass
    static let barSolid = 0.0
    static let nowPlayingBlur = 1.0     // with 0.75 fill, close to the thick material Now Playing had before
    static let nowPlayingSolid = 0.75
    static let nowPlayingColour = 0.98  // it was the window's colour strength × 1.4

    /// With little blur, a surface keeps some of the window's colour, so its text stays readable over whatever is
    /// under it: the same floor as the window's, fading out as the blur takes over.
    static func readable(solid: Double, blur: Double) -> Double { max(solid, minWindowOpacity * (1 - blur)) }
}

/// The player bar: Liquid Glass (the system's, reacts to the pointer), or Frosted (a plain blur you can thin).
enum BarStyle: String, CaseIterable, Identifiable {
    case glass, frosted
    var id: String { rawValue }
    var label: String { self == .glass ? "Liquid Glass" : "Frosted" }
}

/// The parts of the window Settings › Appearance › Surfaces can change one by one.
enum SurfacePart: String, CaseIterable, Identifiable {
    case main, sidebar, bar, nowPlaying
    var id: String { rawValue }
    var label: String {
        switch self { case .main: "Main area"; case .sidebar: "Sidebar"; case .bar: "Player bar"; case .nowPlaying: "Now Playing" }
    }
}

enum Appearance: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
    var colorScheme: ColorScheme? {
        switch self { case .system: nil; case .light: .light; case .dark: .dark }
    }
}

/// The Settings window (⌘,): tabs with symbols along the top, the way the Mac's own apps do it.
struct SettingsView: View {
    var body: some View {
        TabView {
            AppearanceSettings().tabItem { Label("Appearance", systemImage: "paintbrush") }
            TrackpadSettings().tabItem { Label("Trackpad", systemImage: "hand.point.up.left") }
            PlaybackSettings().tabItem { Label("Playback", systemImage: "play.circle") }
            LyricsSettings().tabItem { Label("Lyrics", systemImage: "quote.bubble") }
            DiscordSettings().tabItem { Label("Discord", systemImage: "person.wave.2") }
            AccountSettings().tabItem { Label("Account", systemImage: "person.crop.circle") }
            ServerSettings().tabItem { Label("Server", systemImage: "server.rack") }
            FootprintSettings().tabItem { Label("Footprint", systemImage: "gauge.with.dots.needle.33percent") }
        }
        .frame(width: 620)
        .background(KeepOnScreen())
    }
}

/// Moves the Settings window up when a taller tab would push its bottom off the screen. The window grows downward
/// from where its top was left, so a window opened low ran 62 pt past the bottom (Appearance, 7 Oct) even though
/// every page fits the screen's height.
private struct KeepOnScreen: NSViewRepresentable {
    func makeNSView(context: Context) -> KeepOnScreenView { KeepOnScreenView() }
    func updateNSView(_ view: KeepOnScreenView, context: Context) {}
}

final class KeepOnScreenView: NSView {
    private var observer: NSObjectProtocol?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        guard let window else { return }
        #if DEBUG
        SelfTest.keepOutOfSight(window)
        #endif
        observer = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.nudge() }
        }
        nudge()
    }

    isolated deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    private func nudge() {
        guard let window, let screen = window.screen?.visibleFrame else { return }
        var frame = window.frame
        guard frame.minY < screen.minY else { return }
        frame.origin.y = min(screen.minY, screen.maxY - frame.height)
        window.setFrameOrigin(frame.origin)
    }
}

private struct AppearanceSettings: View {
    @AppStorage("appearance") private var appearance = Appearance.system
    @AppStorage("windowOpacity") private var windowOpacity = Look.windowOpacity
    @AppStorage("windowBlur") private var windowBlur = Look.windowBlur
    @AppStorage("artStrength") private var artStrength = Look.artStrength
    @AppStorage("animateBackdrop") private var animateBackdrop = Look.animateBackdrop
    @AppStorage("buttonFeedback") private var buttonFeedback = Look.buttonFeedback
    @AppStorage("animatedSpeaker") private var animatedSpeaker = Look.animatedSpeaker
    @AppStorage("coverTilt") private var coverTilt = Look.coverTilt
    @AppStorage("textScale") private var textScale = Look.textScale
    @AppStorage("cardSize") private var cardSize = Double(Look.cardSize)
    // which sections are open, remembered; Colours (seven rows) starts closed
    @AppStorage("settings.open.window") private var openWindow = true
    @AppStorage("settings.open.sizes") private var openSizes = true
    @AppStorage("settings.open.show") private var openShow = true
    @AppStorage(AppLook.key) private var look = AppLook.standard
    @AppStorage("settings.open.colours") private var openColours = false
    @AppStorage("settings.open.surfaces") private var openSurfaces = true
    @AppStorage("settings.surfacePart") private var part = SurfacePart.main
    @AppStorage("sidebarBlur") private var sidebarBlur = Look.sidebarBlur
    @AppStorage("sidebarSolid") private var sidebarSolid = Look.sidebarSolid
    @AppStorage("barStyle") private var barStyle = BarStyle.glass
    @AppStorage(GlassSetting.key) private var liquidGlass = true
    @AppStorage("barBlur") private var barBlur = Look.barBlur
    @AppStorage("barSolid") private var barSolid = Look.barSolid
    @AppStorage("nowPlayingBlur") private var nowPlayingBlur = Look.nowPlayingBlur
    @AppStorage("nowPlayingSolid") private var nowPlayingSolid = Look.nowPlayingSolid
    @AppStorage("nowPlayingColour") private var nowPlayingColour = Look.nowPlayingColour
    @Environment(ThemeStore.self) private var theme

    var body: some View {
        Form {
            Section(isExpanded: $openWindow) {
                Picker("Theme", selection: $appearance) {
                    ForEach(Appearance.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                if #available(macOS 26, *) {
                    Toggle(isOn: $liquidGlass) {
                        Text("Liquid Glass")
                        Text("Off: the frosted materials of earlier macOS versions.")
                            .foregroundStyle(.secondary)
                    }
                }
                Toggle(isOn: $buttonFeedback) {
                    Text("Button feedback")
                    Text("A soft highlight and a small press on buttons.")
                        .foregroundStyle(.secondary)
                }
                Toggle(isOn: $coverTilt) {
                    Text("Covers tilt toward the pointer")
                    Text("Covers tilt toward the pointer. Uses CPU while you hover.")
                        .foregroundStyle(.secondary)
                }
                Toggle(isOn: $animatedSpeaker) {
                    Text("Moving bars on the playing song")
                    Text("macOS animates them, not the app: no measurable cost.").foregroundStyle(.secondary)
                }
                Toggle(isOn: $animateBackdrop) {
                    Text("Moving background")
                    // measured 7 Oct, a debug build on an Apple silicon Mac, a song playing: still vs moving
                    Text("Uses about 5% more CPU, and 10–14% more in Now Playing.")
                        .foregroundStyle(.secondary)
                }
                Text("Reduce Motion and Reduce Transparency in System Settings › Accessibility override these and the surfaces below.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: {
                Text("Window")
            }

            // each part of the window on its own: pick a part, its blur and fill are under it
            Section(isExpanded: $openSurfaces) {
                Picker("Part", selection: $part) {
                    ForEach(SurfacePart.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                switch part {
                case .main:
                    LabeledContent("Blur") { RangeSlider(value: $windowBlur, low: "Clear", high: "Frosted") }
                    LabeledContent("Transparency") { RangeSlider(value: $windowOpacity, in: Look.minWindowOpacity...1, low: "See-through", high: "Solid") }
                    LabeledContent("Colour strength") { RangeSlider(value: $artStrength, low: "Soft", high: "Vivid") }
                    surfaceNote("Behind lists and Home. The colour comes from Colours › Background.")
                case .sidebar:
                    LabeledContent("Blur") { RangeSlider(value: $sidebarBlur, low: "Glass", high: "Frosted") }
                    LabeledContent("Transparency") { RangeSlider(value: $sidebarSolid, low: "See-through", high: "Solid") }
                    surfaceNote("Frost and colour over the sidebar's glass.")
                case .bar:
                    Picker("Style", selection: $barStyle) {
                        ForEach(BarStyle.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    if barStyle == .frosted {
                        LabeledContent("Blur") { RangeSlider(value: $barBlur, low: "Clear", high: "Frosted") }
                    }
                    LabeledContent("Transparency") { RangeSlider(value: $barSolid, low: "See-through", high: "Solid") }
                    surfaceNote(barStyle == .glass ? "Liquid Glass bends the light and reacts to the pointer. Its tint is in Colours › Player bar."
                                                   : "A plain blur of what scrolls under the bar. Its tint is in Colours › Player bar.")
                case .nowPlaying:
                    LabeledContent("Blur") { RangeSlider(value: $nowPlayingBlur, low: "Clear", high: "Frosted") }
                    LabeledContent("Transparency") { RangeSlider(value: $nowPlayingSolid, low: "See-through", high: "Solid") }
                    LabeledContent("Colour strength") { RangeSlider(value: $nowPlayingColour, low: "Soft", high: "Vivid") }
                    surfaceNote("The full-window view (⇧⌘F).")
                }
            } header: {
                Text("Surfaces")
            }

            Section(isExpanded: $openSizes) {
                LabeledContent("Text size") { RangeSlider(value: $textScale, in: 0.85...1.4, low: "Smaller", high: "Larger") }
                LabeledContent("Card size") { RangeSlider(value: $cardSize, in: 116...210, low: "Small", high: "Large") }
                // the sizes, live: a song row and a card as they will look
                HStack(alignment: .center, spacing: 16) {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(.linearGradient(colors: [.pink.opacity(0.7), .purple.opacity(0.6)], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: cardSize * 0.45, height: cardSize * 0.45)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Song title").textStyle(.body, weight: .medium)
                        Text("Artist").textStyle(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .environment(\.textScale, textScale)
                .animation(.snappy(duration: 0.2), value: textScale)
                .animation(.snappy(duration: 0.2), value: cardSize)
                Text("Lists, cards, the player and Now Playing. The card is shown at half size.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: {
                Text("Sizes")
            }

            Section {
                Picker("Look", selection: $look) {
                    ForEach(AppLook.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                Text(look == .classic
                     ? "As in Apple's apps: the places in the sidebar, Home as shelves, ⌘K goes to Search."
                     : "The redesign: pictures in the sidebar, Now Playing and Up Next on Home, a command bar in the toolbar.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section(isExpanded: $openShow) {
                ForEach(Shown.groups, id: \.0) { group, parts in
                    LabeledContent(group) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(parts) { ShownToggle(part: $0) }
                        }
                    }
                }
            } header: {
                Text("Show")
            }

            Section(isExpanded: $openColours) {
                ForEach(ThemeStore.Element.allCases) { ThemeRow(element: $0) }
                HStack(alignment: .firstTextBaseline) {
                    Text("Song: the playing cover's colour. Custom: type a hex code or click the swatch.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Menu("Set all") {
                        ForEach(ThemeStore.Mode.allCases) { mode in Button("All \(mode.label)") { theme.setAll(mode) } }
                    }
                    .fixedSize()
                }
            } header: {
                Text("Colours")
            }

            Section {
                HStack {
                    Text("Every setting on this page back to how it came").foregroundStyle(.secondary)
                    Spacer()
                    Button("Reset all") {
                        windowOpacity = Look.windowOpacity
                        windowBlur = Look.windowBlur
                        artStrength = Look.artStrength
                        sidebarBlur = Look.sidebarBlur
                        sidebarSolid = Look.sidebarSolid
                        barStyle = .glass
                        barBlur = Look.barBlur
                        barSolid = Look.barSolid
                        nowPlayingBlur = Look.nowPlayingBlur
                        nowPlayingSolid = Look.nowPlayingSolid
                        nowPlayingColour = Look.nowPlayingColour
                        animateBackdrop = Look.animateBackdrop
                        buttonFeedback = Look.buttonFeedback
                        animatedSpeaker = Look.animatedSpeaker
                        coverTilt = Look.coverTilt
                        textScale = Look.textScale
                        cardSize = Double(Look.cardSize)
                        theme.reset()
                    }
                }
            }
        }
        .settingsPage()
        .animation(.snappy(duration: 0.25), value: [openWindow, openSizes, openColours, openSurfaces])
        .animation(.snappy(duration: 0.25), value: part)
        // Colours opens on its own: with everything open the page was 1,165 pt tall (measured 6 Oct). The page now
        // scrolls past the screen's height anyway (SettingsPage), but one long scroll is worse than a short page.
        .onChange(of: openColours) { _, open in if open { openWindow = false; openSizes = false; openSurfaces = false } }
        .onChange(of: openWindow) { _, open in if open { openColours = false } }
        .onChange(of: openSizes) { _, open in if open { openColours = false } }
        .onChange(of: openSurfaces) { _, open in if open { openColours = false } }
    }

    private func surfaceNote(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }
}

/// One coloured element: System, Song or Custom. Song shows the colour it is taking now; Custom adds a hex code and a swatch.
private struct ThemeRow: View {
    let element: ThemeStore.Element
    @Environment(ThemeStore.self) private var theme

    var body: some View {
        LabeledContent {
            HStack(spacing: 10) {
                switch theme.mode(element) {
                case .custom:
                    HexColorControl(hex: Binding(get: { theme.hex(element) }, set: { theme.setHex($0, for: element) }))
                case .song:
                    Circle().fill(theme.songColor ?? Color.secondary.opacity(0.3)).frame(width: 14, height: 14)
                        .help(theme.songColor == nil ? "No colourful cover playing: the system's colour is used" : "The playing cover's colour")
                case .system:
                    EmptyView()
                }
                Picker(element.title, selection: Binding(get: { theme.mode(element) }, set: { theme.setMode($0, for: element) })) {
                    ForEach(ThemeStore.Mode.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
        } label: {
            Text(element.title)
            Text(element.detail)
        }
    }
}

private struct TrackpadSettings: View {
    @AppStorage("haptics") private var haptics = true

    var body: some View {
        Form {
            Section {
                Toggle("Haptic ticks", isOn: $haptics)
            } footer: {
                Text("Light ticks while you drag the volume or the progress line.")
                    .foregroundStyle(.secondary)
            }
            Section("Gestures") {
                LabeledContent("Two-finger swipe on the player") { Text("Next / previous song").foregroundStyle(.secondary) }
                LabeledContent("Pinch out on the player") { Text("Open Now Playing").foregroundStyle(.secondary) }
                LabeledContent("Pinch in on Now Playing") { Text("Close it").foregroundStyle(.secondary) }
            }
        }
        .settingsPage()
    }
}

/// Settings › Playback.
private struct PlaybackSettings: View {
    @AppStorage("versionPreference") private var version = "explicit"
    @AppStorage("preferredSource") private var preferredSource = ""        // "" = Automatic (Track.preferredSource)
    @AppStorage("autoplay") private var autoplay = true                     // also ∞ in Up Next
    @AppStorage("autoplaySkipsRecent") private var skipsRecent = true       // Player.autoplaySkipsRecent
    @AppStorage("gapless") private var gapless = false                       // Player.gapless
    @AppStorage("crossfeed") private var crossfeed = false                   // SoundChain.crossfeeding
    @AppStorage("crossfadeSeconds") private var crossfade = 0.0              // Player.crossfade
    @AppStorage("vocalClarity") private var vocalClarity = 0.0               // SoundChain.vocalClarity
    @AppStorage("loudnessCompensation") private var loudness = false         // SoundChain.loudnessCompensation
    @AppStorage("bassHarmonics") private var bassHarmonics = 0.0              // SoundChain.bassHarmonics
    @AppStorage("levelTarget") private var levelTarget = -14.0               // Leveller.target
    @AppStorage("bypassEffects") private var bypass = false                  // SoundChain.bypassing
    @Environment(Player.self) private var player

    var body: some View {
        Form {
            Section {
                Toggle("Autoplay", isOn: $autoplay)
                    .onChange(of: autoplay) { _, on in if on { player.upNextChanged() } }
                Toggle("Skip songs I played or skipped lately", isOn: $skipsRecent)
                    .disabled(!autoplay)
            } header: {
                Text("Autoplay")
            } footer: {
                Text("When Up Next runs low, songs like the last one are added. They leave out your last 50 songs unless you switch that off.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Picker("Preferred Source", selection: $preferredSource) {
                    Text("Automatic").tag("")
                    Divider()
                    Text("YouTube Music").tag("ytmusic")
                    Text("JioSaavn").tag("jiosaavn")
                    Text("YouTube").tag("youtube")
                }
                Picker("Version", selection: $version) {
                    Text("Explicit").tag("explicit")
                    Text("Clean").tag("clean")
                }
                .pickerStyle(.segmented)
            } footer: {
                Text("For songs found on more than one source, or in both versions. Applies to songs listed from now on.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle(isOn: $bypass) {
                    Text("Bypass effects")
                    Text("A/B comparison: plays without equalizer, headphone correction, crossfeed, vocal presence, psychoacoustic bass and loudness compensation. Normalization and the limiter stay on, so the level stays comparable.")
                        .foregroundStyle(.secondary)
                }
                .onChange(of: bypass) { _, _ in SoundChain.shared.bypassChanged() }
            } header: {
                Text("Compare")
            }
            Section {
                // measured 28 Oct: 0.10 s of one core to measure a 4-minute song (12 songs from the cache), once; then the
                // gain, 0.0009% of one core (an hour of stereo), in the equalizer's tap (0.12% with all 14 filters, 25 Oct)
                Toggle(isOn: Binding(get: { Leveller.shared.on }, set: { Leveller.shared.setOn($0) })) {
                    Text("Loudness normalization")
                    Text("ITU-R BS.1770-4. Measured once per track.")
                        .foregroundStyle(.secondary)
                }
                Picker(selection: $levelTarget) {
                    Text("Quiet, −18 LUFS").tag(-18.0)
                    Text("Normal, −14 LUFS").tag(-14.0)
                    Text("Loud, −11 LUFS").tag(-11.0)
                } label: {
                    Text("Target level")
                    Text("Quieter leaves headroom, so equalizer boosts are not limited as hard.").foregroundStyle(.secondary)
                }
                .disabled(!Leveller.shared.on)
                .onChange(of: levelTarget) { _, _ in SoundChain.shared.levelChanged() }
                // measured 29 Oct: 0.05% of one core (an hour of stereo through it, offline, with true-peak detection); 5 ms of delay
                Toggle(isOn: Binding(get: { Leveller.shared.limiting }, set: { Leveller.shared.setLimiting($0) })) {
                    Text("True-peak limiter")
                    Text("Look-ahead limiter, −1 dBTP ceiling. Prevents clipping when gain is applied.")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Level")
            } footer: {
                Text("Normalization targets −14 LUFS, the level Spotify and YouTube use. Without the limiter, boosts are capped so peaks stay under −1 dBFS.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle(isOn: $gapless) {
                    Text("Gapless playback")
                    Text("Needs the next track cached or downloaded. With an effect on, tracks overlap by 60 ms instead.")
                        .foregroundStyle(.secondary)
                }
                .onChange(of: gapless) { _, _ in player.gaplessChanged() }
                Picker(selection: $crossfade) {
                    Text("Off").tag(0.0)
                    ForEach([2.0, 4, 6, 8, 12], id: \.self) { Text("\(Int($0)) seconds").tag($0) }
                } label: {
                    Text("Crossfade")
                    Text("Equal-power overlap of consecutive tracks.").foregroundStyle(.secondary)
                }
                .onChange(of: crossfade) { _, _ in SoundChain.shared.settingChanged() }
            } header: {
                Text("Between songs")
            }
            Section {
                // measured 28 Oct: 0.026% of one core (an hour of stereo through it, offline)
                Toggle(isOn: $crossfeed) {
                    Text("Headphone crossfeed")
                    Text("Mixes a low-passed copy of each channel into the opposite ear (bs2b).")
                        .foregroundStyle(.secondary)
                }
                .onChange(of: crossfeed) { _, _ in SoundChain.shared.settingChanged() }
                // measured 29 Oct: 0.035% of one core (an hour of stereo through it, offline)
                LabeledContent {
                    Slider(value: $bassHarmonics, in: 0...1)
                        .frame(maxWidth: 180)
                } label: {
                    Text("Psychoacoustic bass" + (bassHarmonics > 0 ? ": \(Int((bassHarmonics * 100).rounded()))%" : ": off"))
                    Text("Adds harmonics of content below 120 Hz, so small drivers imply the fundamental.").foregroundStyle(.secondary)
                }
                .onChange(of: bassHarmonics) { old, new in
                    if (old > 0) != (new > 0) { SoundChain.shared.settingChanged() } else { SoundChain.shared.bassHarmonicsChanged() }
                }
                // two more filters in the equalizer's cascade (its 14 bands: 0.12% of one core, 25 Oct)
                Toggle(isOn: $loudness) {
                    Text("Loudness compensation")
                    Text("Raises the low and high shelves as the volume falls.")
                        .foregroundStyle(.secondary)
                }
                .onChange(of: loudness) { _, _ in SoundChain.shared.loudnessChanged() }
                // measured 28 Oct: 0.021% of one core (an hour of stereo through it, offline)
                LabeledContent {
                    Slider(value: $vocalClarity, in: 0...6, step: 0.5)
                        .frame(maxWidth: 180)
                } label: {
                    Text("Vocal presence" + (vocalClarity > 0 ? String(format: ": +%g dB", vocalClarity) : ": off"))
                    Text("Boosts the center channel at 2.5 kHz. The side channel is unchanged.")
                        .foregroundStyle(.secondary)
                }
                .onChange(of: vocalClarity) { old, new in
                    // on or off: the tap is attached or taken away; otherwise every tap follows the slider at once
                    if (old > 0) != (new > 0) { SoundChain.shared.settingChanged() } else { SoundChain.shared.vocalClarityChanged() }
                }
            } header: {
                Text("Tone")
            }
            StudioSection()
            Section {
                Toggle(isOn: Binding(get: { SoundProfiles.shared.on }, set: { SoundProfiles.shared.setOn($0) })) {
                    Text("Per-output profiles")
                    Text(SoundProfiles.shared.on
                         ? "Now: \(SoundProfiles.shared.output?.name ?? "this output"). Equalizer, headphone correction and crossfeed are saved per output device."
                         : "Equalizer, headphone correction and crossfeed are shared by all outputs.")
                        .foregroundStyle(.secondary)
                }
            }
            HeadphoneSection()
            EqualizerSection()
        }
        .settingsPage()
    }
}

/// When the app asks the server for lyrics (Settings › Lyrics).
enum LyricsFetch: String, CaseIterable, Identifiable {
    case songStart, onOpen
    var id: String { rawValue }
    var label: String { self == .songStart ? "Ahead of time, so they're ready when I open them" : "Only when I open Lyrics" }
}

private struct LyricsSettings: View {
    @AppStorage("lyricsFetch") private var fetch = LyricsFetch.songStart
    @AppStorage("lyricsMotion") private var motion = Look.lyricsMotion
    @AppStorage("geniusNotes") private var genius = false                // experimental, off by default (8 Oct)
    @AppStorage("translateInto") private var translateInto = ""          // LyricsTranslations.target: "" the Mac's own (#19)

    var body: some View {
        Form {
            Section {
                Picker("Load lyrics", selection: $fetch) {
                    ForEach(LyricsFetch.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.radioGroup)
                LabeledContent {
                    RangeSlider(value: $motion, in: 0.3...1.5, low: "Quick", high: "Slow")
                } label: {
                    Text("Line change")
                    Text(String(format: "%.1f s: the light and the scroll move together", motion)).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Ahead of time loads them as a song starts, and the next song's too. Downloaded songs keep theirs offline.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Picker("Translate into", selection: $translateInto) {
                    Text("System language").tag("")
                    Divider()
                    ForEach(LyricsTranslations.choices, id: \.id) { Text($0.name).tag($0.id) }
                }
            } footer: {
                Text("For Translate in Lyrics. This Mac translates them (macOS asks to download a language the first time); what it can't goes to Google. The line under the translation says which.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle(isOn: $genius) {
                    Text("Genius notes")
                    Text("Underlined lines show Genius annotations, and ⓘ shows About This Song. Adds one lookup per song.")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Experimental")
            }
        }
        .settingsPage()
    }
}

private struct DiscordSettings: View {
    @AppStorage("settings.open.share") private var openShare = true
    @AppStorage("settings.open.preview") private var openPreview = true
    @Environment(Presence.self) private var presence
    @State private var messageDraft = ""                 // applied on Return: each change is a command to Discord

    var body: some View {
        @Bindable var presence = presence
        Form {
            Section {
                Toggle("Show what I'm listening to", isOn: Binding(get: { presence.enabled }, set: { presence.setEnabled($0) }))
                LabeledContent("Status") { Text(presence.status).foregroundStyle(.secondary) }
                Button("Send a test status") { presence.sendTest() }
            } footer: {
                Text("Needs the Discord app open on this Mac.").foregroundStyle(.secondary)
            }

            Section(isExpanded: $openShare) {
                Picker("Your status line shows", selection: $presence.statusLine) {
                    Text("The song").tag(2)
                    Text("The artist").tag(1)
                    Text("The app's name").tag(0)
                }
                Toggle("The song", isOn: $presence.shareSong)
                Toggle("The artist", isOn: $presence.shareArtist)
                Toggle("The cover", isOn: $presence.shareArt)
                Toggle("The NoNonsenseMusic logo", isOn: $presence.shareLogo)
                Toggle(isOn: $presence.sharePlaylist) {
                    Text("The playlist's name")
                    Text("Adds “from Gym” after the artist when a song plays from a playlist").foregroundStyle(.secondary)
                }
                Toggle("The time bar", isOn: $presence.shareTime)
                Picker("When paused", selection: $presence.whenPaused) {
                    Text("Show a message").tag("message")
                    Text("Keep the song").tag("keep")
                    Text("Clear the status").tag("clear")
                }
                if presence.whenPaused == "message" {
                    TextField("Message", text: $messageDraft, prompt: Text("Nothing playing"))
                        .onSubmit { presence.pausedMessage = messageDraft }
                        .onAppear { messageDraft = presence.pausedMessage }
                }
            } header: {
                Text("Share")
            }



            Section(isExpanded: $openPreview) {
                DiscordPreview()
            } header: {
                Text("What friends see")
            }
        }
        .settingsPage()
    }
}

/// A sketch of the profile card and the member-list line, following the switches. Uses the last song played.
private struct DiscordPreview: View {
    @Environment(Presence.self) private var presence

    var body: some View {
        let track = presence.lastTrack
        let title = track?.title ?? "Blinding Lights"
        let artist = track?.artistLine ?? "The Weeknd"
        VStack(alignment: .leading, spacing: 10) {
            Text("LISTENING TO NONONSENSE").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                if presence.shareArt, let track {
                    ArtworkView(url: track.image, size: 60, radius: 8)
                } else {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.primary.opacity(0.07))
                        .frame(width: 60, height: 60)
                        .overlay { Image(systemName: "music.note").foregroundStyle(.tertiary) }
                }
                VStack(alignment: .leading, spacing: 3) {
                    if presence.shareSong { Text(title).font(.callout.weight(.semibold)).lineLimit(1) }
                    let from = presence.sharePlaylist ? (presence.lastPlaylist ?? (track == nil ? "Gym" : nil)) : nil
                    let state = [presence.shareArtist ? "by \(artist)" : nil, from.map { "from “\($0)”" }].compactMap { $0 }.joined(separator: " · ")
                    if !state.isEmpty { Text(state).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    if presence.shareTime {
                        HStack(spacing: 6) {
                            Text("1:12")
                            Capsule().fill(.primary.opacity(0.15))
                                .overlay(alignment: .leading) { Capsule().fill(.primary.opacity(0.6)).frame(width: 52) }
                                .frame(width: 140, height: 4)
                            Text(formatTime(Double(track?.duration ?? 200)))
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                }
            }
            Divider()
            HStack(spacing: 4) {
                Text("In the member list:").foregroundStyle(.secondary)
                Text("Listening to \(statusLine(title: title, artist: artist))").fontWeight(.medium)
            }
            .font(.caption)
        }
        .padding(.vertical, 4)
    }

    private func statusLine(title: String, artist: String) -> String {
        switch presence.statusLine {
        case 2 where presence.shareSong: title
        case 1 where presence.shareArtist: "by \(artist)"
        default: "NoNonsense"
        }
    }
}

private struct ServerSettings: View {
    @AppStorage("serverURL") private var serverURL = API.defaultServer
    @AppStorage("backendFolder") private var backendFolder = ServerLauncher.defaultBackendFolder
    @AppStorage("serverReload") private var reloads = false
    @Environment(ServerLauncher.self) private var server
    @Environment(LibraryStore.self) private var library
    @State private var serverOK: Bool?
    // drafts, saved on Return: a field bound to the setting saved whatever it showed, even a test window's
    // launch-argument address, when its window closed (that is how 8765 became your saved address, 7 Oct)
    @State private var addressDraft = ""
    @State private var folderDraft = ""

    var body: some View {
        Form {
            Section {
                TextField("Address", text: $addressDraft, prompt: Text(API.defaultServer))
                    .onSubmit {
                        serverURL = addressDraft.trimmingCharacters(in: .whitespaces).isEmpty ? API.defaultServer : addressDraft
                        // the library comes from the new server at once (it kept showing the old one's until a relaunch)
                        Task {
                            await server.ensureRunning()
                            if await Connectivity.shared.checkServer() { await library.refresh() }
                        }
                    }
                    .onAppear { addressDraft = serverURL }
                LabeledContent("Status") {
                    switch serverOK {
                    case .none: Text("Checking…").foregroundStyle(.secondary)
                    case .some(true): Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case .some(false): Label("Not reachable", systemImage: "xmark.circle.fill").foregroundStyle(.red)
                    }
                }
                TextField("Backend folder", text: $folderDraft)
                    .onSubmit { backendFolder = folderDraft }
                    .onAppear { folderDraft = backendFolder }
                LabeledContent("Auto-start") { Text(server.summary).foregroundStyle(.secondary) }
                Toggle(isOn: $reloads) {
                    Text("Reload when the backend's code changes")
                    Text("For developing the server: it restarts whenever its code changes. Uses about 140 MB more memory.")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("Start now") { Task { await server.ensureRunning(); serverOK = await API.health() } }
                        .disabled(serverOK == true)
                    Button("Restart") { Task { await server.restart(); serverOK = await API.health() } }
                        .disabled(server.state != .started)
                        .help("Restart the server the app started")
                    Button("Open server log") { NSWorkspace.shared.open(ServerLauncher.logURL) }
                }
            } footer: {
                Text("With a local address, the app starts the server from this folder when none is running, and stops it when the app quits. Press Return to apply a change.")
                    .foregroundStyle(.secondary)
            }
        }
        .settingsPage()
        .task(id: serverURL) {
            serverOK = nil
            serverOK = await API.health()
        }
    }
}

/// Settings › Account: who is signed in, this Mac's name in the device list, the recovery codes, and Sign Out.
private struct AccountSettings: View {
    @Environment(Account.self) private var account
    @Environment(LibraryStore.self) private var library
    @State private var choosingFiles = false
    @State private var importLink = ""
    @AppStorage("checkUpdates") private var checkUpdates = true      // Updater.enabled reads the same key
    private var importer: SpotifyImporter { .shared }
    @State private var signingOut = false
    @State private var deviceDraft = Account.deviceName      // saved on Return
    @State private var deviceProblem: String?
    @State private var codesLeft: Int?
    @State private var askingPassword = false
    @State private var newCodes: [String]?
    @State private var choosingPicture = false
    @State private var workingOnPicture = false
    @State private var pictureProblem: String?
    private var social: Social { .shared }

    private var signedIn: Bool { account.state == .signedIn }

    /// Runs a change to the picture with "Saving…" showing, and shows the reason when it fails.
    private func changePicture(_ change: () async -> String?) async {
        workingOnPicture = true
        pictureProblem = nil
        pictureProblem = await change()
        workingOnPicture = false
    }

    /// The chosen file made into a small square, and sent. nil, or why not.
    private func choosePicture(_ url: URL) async -> String? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url),
              let made = await Task.detached(priority: .userInitiated, operation: { AvatarMaker.squareJPEG(from: data) }).value
        else { return "That file could not be read as a picture." }
        return await social.setPicture(made)
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Username") {
                    Text(account.user?.username ?? "Not signed in").foregroundStyle(.secondary)
                }
                TextField("Device Name", text: $deviceDraft)
                    .onSubmit { Task { deviceProblem = await account.renameDevice(deviceDraft) } }
                    .onChange(of: deviceDraft) { deviceProblem = nil }
                    .disabled(!signedIn)
                if let deviceProblem {
                    Text(deviceProblem).foregroundStyle(.red)
                }
            }
            if let me = account.user {
                Section {
                    HStack(spacing: 14) {
                        Avatar(name: me.username, size: 56, userID: me.id, version: social.profile?.avatarVersion)
                        Button(workingOnPicture ? "Saving…" : "Choose Photo…") { choosingPicture = true }
                            .disabled(workingOnPicture || social.profile == nil)
                        if social.profile?.avatarVersion != nil {
                            Button("Remove Photo") { Task { await changePicture { await social.removePicture() } } }
                                .disabled(workingOnPicture)
                        }
                    }
                    if let pictureProblem { Text(pictureProblem).foregroundStyle(.red) }
                    Toggle("Let friends see what I'm listening to", isOn: Binding(
                        get: { social.profile?.shareActivity ?? true },
                        set: { share in Task { if let problem = await social.setShareActivity(share) { pictureProblem = problem } } }))
                        .disabled(social.profile == nil)
                } header: {
                    Text("Profile")
                } footer: {
                    Text("Friends see your photo beside your name. With the switch off they see neither the song you are playing nor the last one you played.")
                        .foregroundStyle(.secondary)
                }
                .fileImporter(isPresented: $choosingPicture, allowedContentTypes: [.image]) { result in
                    guard case .success(let url) = result else { return }
                    Task { await changePicture { await choosePicture(url) } }
                }
            }
            Section {
                LabeledContent("Unused Codes") {
                    if let codesLeft {
                        Text("\(codesLeft) of 10").foregroundStyle(codesLeft <= 3 ? .orange : .secondary)
                    } else {
                        Text("–").foregroundStyle(.secondary)
                    }
                }
                Button("New Recovery Codes…") { askingPassword = true }
                    .disabled(!signedIn)
            } header: {
                Text("Recovery Codes")
            }
            Section {
                Button(importer.running ? "Importing…" : "Choose Files…") { choosingFiles = true }
                    .disabled(!signedIn || importer.running)
                TextField("YouTube Playlist", text: $importLink, prompt: Text("music.youtube.com/playlist?list=…"))
                    .onSubmit {
                        guard !importLink.trimmingCharacters(in: .whitespaces).isEmpty else { return }
                        importer.start(link: importLink, library: library)
                        importLink = ""
                    }
                    .disabled(!signedIn || importer.running)
                if let status = importer.status {
                    if status.finished {
                        LabeledContent("Last Import") {
                            Text("\(status.added) of \(status.total) added").foregroundStyle(.secondary)
                        }
                        if !status.missing.isEmpty {
                            DisclosureGroup("Not Found (\(status.total - status.added))") {
                                ForEach(status.missing, id: \.self) { Text($0).foregroundStyle(.secondary) }
                            }
                        }
                    } else {
                        ProgressView(value: Double(status.done), total: Double(max(status.total, 1))) {
                            Text("\(status.done) of \(status.total) songs")
                        }
                    }
                }
                if let problem = importer.problem {
                    Text(problem).foregroundStyle(.red)
                }
            } header: {
                Text("Import from Spotify or YouTube")
            } footer: {
                Text("Spotify: files from exportify.net, or from Spotify's Privacy settings (Download your data). YouTube: a playlist link (press Return), or Google Takeout's playlist files. Only song names and video ids leave this Mac.")
                    .foregroundStyle(.secondary)
            }
            Section {
                LabeledContent("Version") {
                    HStack {
                        Text(Updater.current).foregroundStyle(.secondary)
                        Button("Check Now") { Updater.shared.checkNow() }
                            .disabled(!Updater.shared.canCheck)
                    }
                }
                Toggle(isOn: $checkUpdates) {
                    Text("Check for updates")
                    Text("At every launch and every 4 hours, asks GitHub whether a newer version exists. An update downloads and installs itself when you say so, and only if it is signed by NoNonsenseMusic's release key.")
                        .foregroundStyle(.secondary)
                }
                .onChange(of: checkUpdates) { _, on in Updater.enabled = on }
            } header: {
                Text("Updates")
            }
            Section {
                Button(signingOut ? "Signing Out…" : "Sign Out") {
                    signingOut = true
                    Task { await account.signOut(); signingOut = false }
                }
                .disabled(!signedIn || signingOut)
            }
        }
        .settingsPage()
        .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.commaSeparatedText, .json], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                let opened = urls.filter { $0.startAccessingSecurityScopedResource() }
                importer.start(urls, library: library)
                opened.forEach { $0.stopAccessingSecurityScopedResource() }
            }
        }
        .task(id: account.user?.id) { codesLeft = try? await API.recoveryCodesLeft() }
        .sheet(isPresented: $askingPassword) {
            NewRecoveryCodesSheet(cancel: { askingPassword = false }) { codes in
                askingPassword = false
                newCodes = codes
                codesLeft = codes.count
            }
        }
        .sheet(isPresented: Binding(get: { newCodes != nil }, set: { if !$0 { newCodes = nil } })) {
            RecoveryCodesSheet(codes: newCodes ?? [], username: account.user?.username ?? "") { newCodes = nil }
        }
    }
}

/// A settings page: as tall as its content, but never taller than the screen; past that, it scrolls.
/// Pages used to take their full height (`fixedSize`): Discord with every section open was 983 pt on an 847 pt
/// screen, and its bottom rows were below the screen's edge (measured 6 Oct).
private struct SettingsPage: ViewModifier {
    /// The usable screen, less the Settings window's title bar and tabs (about 80 pt) and a margin.
    private var maxHeight: CGFloat { max(360, (NSScreen.main?.visibleFrame.height ?? 800) - 120) }

    func body(content: Content) -> some View {
        CappedHeight(maxHeight: maxHeight) { content.formStyle(.grouped) }
    }
}

/// Gives its child the child's natural height, up to `maxHeight`; a taller child gets `maxHeight` and scrolls.
/// The natural height is asked with no height proposed (what `fixedSize` does), so it never depends on the frame
/// it produces. Measuring the Form's scroll content instead looped: the content is at least as tall as the frame,
/// so each pass grew it, until AppKit stopped the app (6 Oct).
private struct CappedHeight: Layout {
    var maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let natural = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? natural.width, height: min(natural.height, maxHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

extension View {
    fileprivate func settingsPage() -> some View { modifier(SettingsPage()) }
}

/// Settings › Footprint: what the app and its server use right now, and every choice that costs more, with what it
/// costs (measured) and its switch. The lightest setting is always the default.
private struct FootprintSettings: View {
    @AppStorage("animateBackdrop") private var animateBackdrop = Look.animateBackdrop
    @AppStorage("serverReload") private var reloads = false
    @AppStorage("searchPrefetch") private var searchPrefetch = Prefetcher.searchDefault
    @AppStorage("audioCacheMB") private var cacheMB = AudioCache.defaultLimitMB
    @State private var cacheUsed: Int?

    var body: some View {
        Form {
            Section {
                FootprintReadings()
            } header: {
                Text("Right now")
            } footer: {
                Text("Measured as Activity Monitor measures it, once a second while this page is open. The database is not included.")
                    .foregroundStyle(.secondary)
            }
            // on by default (your choice, 8 Oct): a song played before starts from its file (~0.15 s against ~0.8 s)
            Section {
                Picker(selection: $cacheMB) {
                    Text("Off").tag(0)
                    Text("250 MB").tag(250)
                    Text("500 MB").tag(500)
                    Text("1 GB").tag(1000)
                    Text("2 GB").tag(2000)
                } label: {
                    Text("Keep songs on this Mac")
                    Text("Songs you've played start at once and play offline. The least recently played are removed first.")
                }
                .onChange(of: cacheMB) { Task { await AudioCache.shared.evict(); cacheUsed = await AudioCache.shared.size() } }
                LabeledContent("Used") {
                    HStack {
                        Text(cacheUsed.map { formatBytes($0) } ?? "…").foregroundStyle(.secondary)
                        Button("Clear") { Task { await AudioCache.shared.clear(); cacheUsed = 0 } }
                            .disabled((cacheUsed ?? 0) == 0)
                    }
                }
            } header: {
                Text("Storage")
            }
            .task { cacheUsed = await AudioCache.shared.size() }

            Section {
                DownloadLocation()
            } header: {
                Text("Downloads")
            }

            Section {
                Toggle(isOn: $animateBackdrop) {
                    Text("Moving background")
                    Text("Uses about 5% more CPU while music plays, and 10–14% more in Now Playing.")
                        .foregroundStyle(.secondary)
                }
                // its filters measured on 14 bands in stereo (25 Oct): 0.12% of one core; its curve is in Settings › Playback
                Toggle(isOn: Binding(get: { Equalizer.shared.on }, set: { Equalizer.shared.setOn($0) })) {
                    Text("Equalizer")
                    Text("About 0.1% of one core during playback. Its bands are in Settings › Playback.")
                        .foregroundStyle(.secondary)
                }
                Toggle(isOn: Binding(get: { Leveller.shared.on }, set: { Leveller.shared.setOn($0) })) {
                    Text("Loudness normalization")
                    Text("About 0.1 s of one core to measure each new track, under 0.1% during playback.")
                        .foregroundStyle(.secondary)
                }
                Toggle(isOn: Binding(get: { Leveller.shared.limiting }, set: { Leveller.shared.setLimiting($0) })) {
                    Text("True-peak limiter")
                    Text("Uses about 0.05% of one core while music plays.")
                        .foregroundStyle(.secondary)
                }
                Toggle(isOn: Binding(get: { SoundChain.crossfeeding }, set: {
                    UserDefaults.standard.set($0, forKey: "crossfeed")
                    SoundChain.shared.settingChanged()
                })) {
                    Text("Headphone crossfeed")
                    Text("Uses about 0.03% of one core while music plays.")
                        .foregroundStyle(.secondary)
                }
                LabeledContent {
                    Text(SoundChain.vocalClarity > 0 ? String(format: "+%g dB", SoundChain.vocalClarity) : "Off")
                } label: {
                    Text("Vocal presence")
                    Text("About 0.02% of one core while on. Its slider is in Settings › Playback.").foregroundStyle(.secondary)
                }
                LabeledContent {
                    Text(SoundChain.bassHarmonics > 0 ? "\(Int((SoundChain.bassHarmonics * 100).rounded()))%" : "Off")
                } label: {
                    Text("Psychoacoustic bass")
                    Text("About 0.04% of one core while on. Its slider is in Settings › Playback.").foregroundStyle(.secondary)
                }
                Picker(selection: $searchPrefetch) {
                    Text("None").tag(0)
                    Text("The top result").tag(1)
                    Text("The top 5").tag(5)
                } label: {
                    Text("Get search results ready")
                    Text("Songs looked up ahead start sooner. Each lookup goes to YouTube from this Mac.")
                        .foregroundStyle(.secondary)
                }
                Toggle(isOn: $reloads) {
                    Text("Reload the server when its code changes")
                    Text("Uses about 140 MB more memory. Takes effect when the server restarts.")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Costs more: off unless you turn it on")
            } footer: {
                Text("Measured on an Apple silicon Mac with a song playing. At these defaults the main window and Now Playing each use about 1% of one core.")
                    .foregroundStyle(.secondary)
            }
        }
        .settingsPage()
    }
}

/// Settings › Footprint › Downloads: the folder songs download to, and a way to choose another. Choosing one moves the
/// songs already downloaded there (DownloadStore.moveTo); the choice is saved only once every file is there, and the
/// app opens it at launch. The same row as the Windows app's Settings › Storage › Download location (15 Oct).
private struct DownloadLocation: View {
    @Environment(DownloadStore.self) private var downloads
    @AppStorage("downloadFolder") private var chosenFolder = ""    // a path; empty: the app's own (DownloadStore reads it)
    /// Why the last move failed, until the next one.
    @State private var failure: String?

    var body: some View {
        let busy = downloads.moving || !downloads.inProgress.isEmpty
        let note = self.note
        LabeledContent {
            HStack {
                Button("Change…") { choose() }
                    .disabled(busy)
                if let folder = downloads.folder {
                    Button("Show in Finder") { NSWorkspace.shared.open(folder) }
                }
                if !chosenFolder.isEmpty {
                    Button("Use Default") { move(to: nil) }
                        .disabled(busy)
                }
            }
        } label: {
            Text("Download location")
            Text(note.text).foregroundStyle(note.warning ? .red : .secondary)
        }
        .selfTestFrame("settings.downloadLocation")
        #if DEBUG
        .onChange(of: note.text, initial: true) { SelfTest.downloadLocationNote = note.text }
        #endif
    }

    /// The folder (~ for your home folder), or what is happening to it.
    private var note: (text: String, warning: Bool) {
        let shown = downloads.folder ?? downloads.missingFolder ?? downloads.defaultFolder
        let path = (shown.path as NSString).abbreviatingWithTildeInPath
        if downloads.moving { return ("Moving your downloads…", false) }
        if let failure { return (failure, true) }
        if !downloads.available { return ("Not found: \(path). Connect its drive, or choose another folder.", true) }
        if !downloads.inProgress.isEmpty { return ("\(path)\nIt can be changed once the downloads in progress finish.", false) }
        return (path, false)
    }

    /// The system's folder picker, at the folder in use; the folder chosen takes every download.
    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = downloads.folder
        panel.prompt = "Choose"
        panel.message = "Download songs to"
        guard panel.runModal() == .OK, let target = panel.url else { return }
        move(to: target)
    }

    /// `target` nil: back to the app's own folder, and the choice forgotten.
    private func move(to target: URL?) {
        failure = nil
        Task {
            do {
                try await downloads.moveTo(target ?? downloads.defaultFolder)
                chosenFolder = target?.path ?? ""
            } catch {
                failure = "Couldn't move your downloads there: \(error.localizedDescription)"
            }
        }
    }
}

/// The two live rows, in a view of their own with their own meter: once a second only these redraw. When the meter
/// lived in the page, every reading redrew the whole page, and the page's redrawing was most of what it measured
/// (Footprint said ~1.8% while `top` said 0.9% for the same app, 7 Oct).
private struct FootprintReadings: View {
    @Environment(ServerLauncher.self) private var server
    @State private var meter = FootprintMeter()

    var body: some View {
        Group {
            LabeledContent("This app") { reading(meter.app) }
            LabeledContent("Server") {
                if let s = meter.server { reading(s) }
                else { Text(server.state == .alreadyRunning ? "Started outside the app: not measured" : "Not running").foregroundStyle(.secondary) }
            }
        }
        .task {
            while !Task.isCancelled {
                meter.update(serverPIDs: server.serverPIDs)
                #if DEBUG
                SelfTest.footprint = (meter.app, meter.server)
                #endif
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func reading(_ r: FootprintMeter.Reading?) -> some View {
        Group {
            if let r {
                Text(String(format: "%.1f%% CPU · %@", r.cpu, formatBytes(Int(r.memory))) + (r.processes > 1 ? " in \(r.processes) processes" : ""))
                    .monospacedDigit()
            } else {
                Text("Measuring…").foregroundStyle(.secondary)
            }
        }
    }
}

/// A slider with its two ends named: "See-through ⟷ Solid".
private struct RangeSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let low: String
    let high: String

    init(value: Binding<Double>, in range: ClosedRange<Double> = 0...1, low: String, high: String) {
        _value = value
        self.range = range
        self.low = low
        self.high = high
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(low).font(.caption).foregroundStyle(.secondary)
            Slider(value: $value, in: range)
            Text(high).font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// A colour as a hex code and a swatch (the system colour picker), kept in step: change either one.
/// A code that does not parse is put back to the current colour when you press Return.
struct HexColorControl: View {
    @Binding var hex: String
    @State private var draft = ""

    var body: some View {
        HStack(spacing: 8) {
            TextField("Hex", text: $draft, prompt: Text("#RRGGBB"))
                .labelsHidden()
                .font(.body.monospaced())
                .frame(width: 92)
                .onSubmit { if let color = Color(hex: draft) { hex = color.hexString } else { draft = hex } }
            ColorPicker("Colour", selection: Binding(get: { Color(hex: hex) ?? .accentColor }, set: { hex = $0.hexString }),
                        supportsOpacity: false)
                .labelsHidden()
        }
        .onAppear { draft = hex }
        .onChange(of: hex) { _, new in draft = new }
    }
}

/// One Settings › Appearance › Show switch.
private struct ShownToggle: View {
    let part: Shown
    @AppStorage private var isOn: Bool

    init(part: Shown) {
        self.part = part
        _isOn = AppStorage(wrappedValue: part.on, part.key)
    }

    var body: some View { Toggle(part.label, isOn: $isOn) }
}
