import Foundation
import NaturalLanguage
import Observation

/// A song's lyrics in another language, line by line, by the server (POST /translate), which reads each line in its own
/// language and script. Here the whole song was taken for one language, so a Hindi song with English lines was read as
/// English, and Punjabi in Latin letters as Hindi (23 Dec). Asked for once per song and language, and kept until the app
/// quits. Shared by the Mac and the iPhone.
@MainActor
@Observable
final class LyricsTranslations {
    static let shared = LyricsTranslations()

    /// A song in one target language, by the server's code for it (`target`). Another language in Settings › Lyrics ›
    /// Translate into translates the song again, and the first one chosen back shows without asking (#19).
    nonisolated struct Key: Hashable, Sendable {
        let song: String
        let target: String
    }
    /// One translated line per lyric line ("" where there is nothing to show under it).
    private(set) var lines: [Key: [String]] = [:]
    /// Songs whose lyrics are in that language already: nothing to translate.
    private(set) var alreadyIn: Set<Key> = []
    private(set) var failed: Set<Key> = []
    @ObservationIgnored private var asking: Set<Key> = []

    /// Translates the song unless that is done, on its way or failed (`retry`). It goes on when the panel closes meanwhile.
    func ask(_ key: Key, for track: Track, _ lyrics: [LyricLine]) {
        guard lines[key] == nil, !alreadyIn.contains(key), !failed.contains(key), !asking.contains(key) else { return }
        if let provided = Self.provided(lyrics, in: key.target) { lines[key] = provided; return }
        asking.insert(key)
        Task {
            defer { asking.remove(key) }
            guard let answer = try? await API.translate(lyrics.map(\.text), of: track, to: key.target),
                  answer.same || answer.lines.count == lyrics.count else { failed.insert(key); return }
            if answer.same { alreadyIn.insert(key) } else { lines[key] = answer.lines }
        }
    }

    /// Try Again.
    func retry(_ key: Key, for track: Track, _ lyrics: [LyricLine]) {
        failed.remove(key)
        ask(key, for: track, lyrics)
    }

    /// The uploader's own translation of each line (the server splits it off the line) when it is written in `target`;
    /// nil otherwise. In Latin letters it is mostly English, so it is never taken for Hinglish.
    static func provided(_ lyrics: [LyricLine], in target: String) -> [String]? {
        let given = lyrics.map { $0.translation ?? "" }
        guard target != hinglish, given.contains(where: { !$0.isEmpty }) else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(given.joined(separator: "\n"))
        return recognizer.dominantLanguage.map { base($0.rawValue) == base(target) } == true ? given : nil
    }

    private static func base(_ code: String) -> Substring { code.prefix { $0 != "-" } }

    /// Settings › Lyrics › Translate into (`translateInto`): one of `choices`, or "" for this device's own language. A
    /// language no longer offered is the device's own again.
    static func target(_ chosen: String) -> String {
        choices.contains { $0.id == chosen } ? chosen : code(for: Locale.current.language)
    }

    /// `language` as the server takes it: "es", "hi"; Chinese as "zh-CN" or "zh-TW" by its script (a plain "zh" is read as
    /// simplified, #19).
    static func code(for language: Locale.Language) -> String {
        let code = language.languageCode?.identifier ?? "en"
        guard code == "zh" else { return code }
        return language.maximalIdentifier.contains("-Hant") ? "zh-TW" : "zh-CN"
    }

    /// Hindi in Latin letters, as most people text it. Its code says the script (BCP 47).
    static let hinglish = "hi-Latn"

    /// The languages offered besides the device's own, with their own names, in the order of those names. The Windows and
    /// Android app offers the same list (#19).
    static let choices: [(id: String, name: String)] = [
        ("id", "Bahasa Indonesia"), ("de", "Deutsch"), ("en", "English"), ("es", "Español"), ("fr", "Français"),
        (hinglish, "Hinglish"), ("it", "Italiano"), ("nl", "Nederlands"), ("pl", "Polski"), ("pt", "Português"), ("vi", "Tiếng Việt"),
        ("tr", "Türkçe"), ("ru", "Русский"), ("uk", "Українська"), ("ar", "العربية"), ("hi", "हिन्दी"), ("th", "ไทย"),
        ("ja", "日本語"), ("zh-CN", "简体中文"), ("zh-TW", "繁體中文"), ("ko", "한국어"),
    ]
}
