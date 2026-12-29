import SwiftUI

/// The song's lyrics in place of its cover. Timed: the line being sung bright and large, the rest dim, kept in view as
/// it moves; a tap on a line goes there. Plain: just the text. Asked for when first shown. Translate (labelled, like
/// the Mac's) puts each line's translation under it; with Genius notes on (Settings › Lyrics), underlined lines open
/// their note and ⓘ opens About This Song.
struct LyricsPanel: View {
    @Environment(LyricsStore.self) private var lyrics
    @Environment(Player.self) private var player
    let track: Track
    @AppStorage("geniusNotes") private var genius = false              // Settings › Lyrics › Genius notes (experimental)
    @AppStorage("lyricsTranslated") private var translating = false    // stays on for the next song
    @AppStorage("translateInto") private var translateInto = ""        // Settings › Lyrics › Translate into; "" this device's own
    @State private var openNote: OpenNote?
    @State private var aboutShown = false

    var body: some View {
        let state = lyrics.state(for: track)
        let notes = genius ? lyrics.notes[track.id] : nil
        let target = LyricsTranslations.target(translateInto)
        let key = LyricsTranslations.Key(song: track.id, target: target)
        let store = LyricsTranslations.shared
        let found: Lyrics? = if case .found(let lyrics) = state, !lyrics.lines.isEmpty { lyrics } else { nil }
        let byLine = found.flatMap { notes?.byLine($0.lines) } ?? [:]

        VStack(alignment: .leading, spacing: 8) {
            // with Translate on, the language menu says "Already in English" when there is nothing to translate into it, so
            // another language is one pick away
            header(canTranslate: found != nil, already: store.alreadyIn.contains(key), notes: notes)
            if translating, let found, store.failed.contains(key) {
                HStack(spacing: 10) {
                    Text("Couldn't translate these lyrics").font(.caption).opacity(0.6)
                    Button("Try Again") { store.retry(key, for: track, found.lines) }.font(.caption.weight(.semibold))
                }
            }
            // the lyrics stay while their translation is on its way, and it comes in under each line
            content(state, byLine: byLine, translations: translating ? store.lines[key] : nil)
        }
        .onChange(of: translating && found != nil ? key : nil, initial: true) { _, wanted in
            if let wanted, let found { store.ask(wanted, for: track, found.lines) }
        }
        .foregroundStyle(.white)
        .task(id: track.id) { if lyrics.state(for: track) == nil { lyrics.fetch(track) } }
        .sheet(item: $openNote) { opened in NoteSheet(opened: opened, url: notes?.url) }
        .sheet(isPresented: $aboutShown) { if let about = notes?.about { AboutSheet(about: about, url: notes?.url) } }
    }

    // MARK: header

    private func header(canTranslate: Bool, already: Bool, notes: GeniusNotes?) -> some View {
        HStack(spacing: 8) {
            if canTranslate {
                // a labelled toggle, filled while on: the bubble icon alone said nothing about what it did
                Button { translating.toggle() } label: {
                    Label("Translate", systemImage: "translate").pill(filled: translating)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isToggle)
                .accessibilityValue(translating ? "On" : "Off")
                if translating {
                    Menu {
                        Picker("Translate into", selection: $translateInto) {
                            Text("System language").tag("")
                            ForEach(LyricsTranslations.choices, id: \.id) { Text($0.name).tag($0.id) }
                        }
                    } label: {
                        Text(already ? "Already in \(targetName)" : targetName).lineLimit(1).pill(filled: false)
                    }
                }
            }
            Spacer(minLength: 0)
            if let about = notes?.about, !about.isEmpty {
                Button { aboutShown = true } label: { Image(systemName: "info").pill(filled: false, round: true) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("About this song")
            }
        }
        .frame(minHeight: 30)
    }

    /// The language translated into, by its own name ("English", "हिन्दी"): the one chosen, else this device's.
    private var targetName: String {
        if let chosen = LyricsTranslations.choices.first(where: { $0.id == translateInto }) { return chosen.name }
        let code = Locale.current.language.languageCode?.identifier ?? "en"
        return Locale(identifier: code).localizedString(forLanguageCode: code)?.capitalized ?? "Your language"
    }

    // MARK: body

    @ViewBuilder private func content(_ state: LyricsStore.State?, byLine: [Int: GeniusNote], translations: [String]?) -> some View {
        switch state {
        case .found(let found) where found.lines.isEmpty:
            message("Couldn't find lyrics")
        case .found(let found):
            lyricsBody(found, byLine: byLine, translations: translations)
        case .unreachable:
            VStack(spacing: 10) {
                message("Couldn't reach the server")
                Button("Try Again") { lyrics.fetch(track) }.buttonStyle(.bordered).tint(.white)
            }
        case .loading, nil:
            VStack(spacing: 10) {
                ProgressView().tint(.white)
                Text("Finding lyrics…").font(.callout).opacity(0.7)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private func lyricsBody(_ found: Lyrics, byLine: [Int: GeniusNote], translations: [String]?) -> some View {
        if found.synced {
            // one view per song: its loop lights lines by this song's times
            TimedLines(found: found, byLine: byLine, translations: translations, song: track.id) { index in openNoteAt(index, found, byLine) }
                .id(track.id)
        } else {
            PlainLines(found: found, byLine: byLine, translations: translations) { index in openNoteAt(index, found, byLine) }
        }
    }

    private func openNoteAt(_ index: Int, _ found: Lyrics, _ byLine: [Int: GeniusNote]) {
        guard let note = byLine[index] else { return }
        // the lines round the tapped one that the note is about, in these lyrics' words: Genius breaks its lines elsewhere,
        // which showed a line's last word alone on the next one (29 Dec)
        var first = index, last = index
        while byLine[first - 1] == note { first -= 1 }
        while byLine[last + 1] == note { last += 1 }
        // timed lyrics: the note's own card offers Play from Here, since a tap on a noted line opens the note
        let from = found.lines[safe: first]?.startMs.map { Double($0) / 1000 }
        openNote = OpenNote(line: index, words: found.lines[first...last].map(\.text).joined(separator: "\n"), note: note,
                            playFromHere: from.map { time in { player.play(from: time); openNote = nil } })
    }

    private func message(_ text: String) -> some View {
        Text(text).font(.headline).opacity(0.7).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A Genius note a tap opened: the lyrics it is about, and (timed lyrics) a way to play from there.
private struct OpenNote: Identifiable {
    let line: Int
    let words: String
    let note: GeniusNote
    let playFromHere: (() -> Void)?
    var id: Int { line }
}

// MARK: - the lines

private extension View {
    /// A capsule button's face on the cover's dark gradient: filled white while on, a faint white ground while off.
    /// `round`: a single symbol, as a circle of the same height.
    func pill(filled: Bool, round: Bool = false) -> some View {
        self.font(.footnote.weight(.semibold))
            .frame(width: round ? 18 : nil, height: 18)
            .padding(.horizontal, round ? 7 : 12).padding(.vertical, 7)
            .background(filled ? Color.white : Color.white.opacity(0.18), in: Capsule())
            .foregroundStyle(filled ? Color.black.opacity(0.85) : Color.white)
    }
}

/// Where the lyrics are from, after their last line, as Apple Music puts its credits. (It sat under Translate, 29 Dec.)
private struct LyricsCredit: View {
    let found: Lyrics

    var body: some View {
        if let source = found.sourceName {
            Text("Lyrics from \(source)").font(.footnote).opacity(0.6).padding(.top, 12)
        }
    }
}

/// Timed lyrics. The line being sung is looked at four times a second, but the view is drawn again only when it changes.
private struct TimedLines: View {
    @Environment(Player.self) private var player
    let found: Lyrics
    let byLine: [Int: GeniusNote]
    let translations: [String]?
    let song: String
    let openNote: (Int) -> Void
    @State private var current: Int?

    var body: some View {
        ScrollViewReader { reader in
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(Array(found.lines.enumerated()), id: \.offset) { i, line in
                        let noted = byLine[i] != nil
                        VStack(alignment: .leading, spacing: 4) {
                            Text(line.text.isEmpty ? "♪" : line.text)
                                .font(.title2.weight(.bold))
                                .underline(noted, pattern: .dot)
                            if let translated = translations?[safe: i], !translated.isEmpty {
                                Text(translated).font(.body).opacity(0.85)
                            }
                        }
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .opacity(i == current ? 1 : 0.35)
                        .scaleEffect(i == current ? 1 : 0.96, anchor: .leading)
                        .contentShape(Rectangle())
                        // not a Button: inside a sheet, one still fires at the end of a slow scroll, which opened a note
                        // or moved the song (29 Dec). A tap ends once the finger moves
                        .onTapGesture {
                            if noted { openNote(i) } else if let ms = line.startMs { player.play(from: Double(ms) / 1000) }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityHint(noted ? "Opens a Genius note" : "Plays from here")
                        .id(i)
                    }
                    LyricsCredit(found: found)
                }
                .padding(.vertical, 120)
            }
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.15),
                                         .init(color: .black, location: 0.85), .init(color: .clear, location: 1)],
                                 startPoint: .top, endPoint: .bottom))
            .onChange(of: current) { _, line in
                guard let line else { return }
                withAnimation(.spring(response: 0.5, dampingFraction: 0.9)) { reader.scrollTo(line, anchor: .center) }
            }
            .animation(.easeOut(duration: 0.3), value: current)
        }
        .task(id: song) {
            current = nil
            while !Task.isCancelled {
                let now = found.line(at: player.livePosition)
                if now != current { current = now }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }
}

/// Plain lyrics (no times): line by line, each with its translation under it when translated.
private struct PlainLines: View {
    let found: Lyrics
    let byLine: [Int: GeniusNote]
    let translations: [String]?
    let openNote: (Int) -> Void

    var body: some View {
        ScrollView(showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: translations == nil ? 4 : 14) {
                ForEach(Array(found.lines.enumerated()), id: \.offset) { i, line in
                    if line.text.isEmpty {
                        Color.clear.frame(height: 10)
                    } else {
                        let noted = byLine[i] != nil
                        let translated = translations?[safe: i].flatMap { $0.isEmpty ? nil : $0 }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(line.text)
                                .font(translated == nil ? .title3.weight(.semibold) : .callout)
                                .opacity(translated == nil ? 1 : 0.6)
                                .underline(noted, pattern: .dot)
                            if let translated { Text(translated).font(.title3.weight(.semibold)) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture { if noted { openNote(i) } }
                    }
                }
                LyricsCredit(found: found)
            }
            .padding(.vertical, 24)
        }
    }
}

// MARK: - Genius

/// A note: the lyrics it is about and a way to play from there, then what is said about them.
private struct NoteSheet: View {
    let opened: OpenNote
    let url: String?

    var body: some View {
        ReadingSheet(title: "Genius Note") {
            VStack(alignment: .leading, spacing: 12) {
                Text(opened.words).font(.title3.bold()).lineLimit(4)
                if let play = opened.playFromHere {
                    Button(action: play) { Label("Play from Here", systemImage: "play.fill").font(.subheadline.weight(.semibold)) }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                }
            }
            Text(opened.note.text).lineSpacing(3).textSelection(.enabled)
            GeniusCredit(url: url, verified: opened.note.verified)
        }
    }
}

/// Genius's About this song: its description, who produced it, what it samples.
private struct AboutSheet: View {
    let about: GeniusAbout
    let url: String?

    var body: some View {
        ReadingSheet(title: "About This Song") {
            if let description = about.description { Text(description).lineSpacing(3).textSelection(.enabled) }
            if !about.producedBy.isEmpty { fact("Produced by", about.producedBy.joined(separator: ", ")) }
            if !about.samples.isEmpty { fact("Samples", about.samples.joined(separator: "\n")) }
            GeniusCredit(url: url, verified: false)
        }
    }

    private func fact(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(value)
        }
    }
}

/// "Genius", a link to the song's page there when there is one: the notes are theirs. "Genius Verified": by an account
/// Genius has verified, the artist's or another's.
private struct GeniusCredit: View {
    let url: String?
    let verified: Bool

    var body: some View {
        let label = verified ? "Genius Verified" : "Genius"
        if let url, let link = URL(string: url) {
            Link(label, destination: link).font(.caption)
        } else {
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }
}
