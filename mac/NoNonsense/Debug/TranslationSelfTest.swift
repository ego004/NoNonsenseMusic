#if DEBUG
import AppKit

/// With `NN_SELFTEST_TRANSLATEINTO=1` (and NN_SELFTEST_VISIBLE=1 with NN_SELFTEST_SNAP=<folder> for pictures): Settings ›
/// Lyrics › Translate into (#19), with made-up songs. Without the internet: the setting's language, the languages offered,
/// their codes, the uploader's translation used only in the chosen language, the Settings menu, and Now Playing's
/// translation following the setting, kept per song and language. With it: a Punjabi song is translated by the server
/// into the chosen language, and again when the language changes; the first language back shows without asking.
extension SelfTest {
    private static var startedTranslateInto = false

    static func runTranslateIntoCheckIfAsked(player: Player, lyrics: LyricsStore) {
        guard ProcessInfo.processInfo.environment["NN_SELFTEST_TRANSLATEINTO"] != nil, !startedTranslateInto else { return }
        startedTranslateInto = true
        Task { @MainActor in
            var failures = 0
            @MainActor func check(_ rule: String, _ ok: Bool, _ got: String = "") {
                if !ok { failures += 1 }
                report("translateinto \(ok ? "PASS" : "FAIL") \(rule)\(ok || got.isEmpty ? "" : " (got \(got))")")
            }
            @MainActor func skip(_ rule: String, _ why: String) { report("translateinto SKIP \(rule): \(why)") }
            @MainActor func until(_ seconds: Double, _ done: () -> Bool) async -> Bool {
                for _ in 0..<Int(seconds * 10) { if done() { return true }; try? await Task.sleep(for: .milliseconds(100)) }
                return done()
            }
            /// Whether `lines` hold a letter in `range` (a script's block of Unicode).
            func written(_ lines: [String]?, in range: ClosedRange<UInt32>) -> Bool {
                lines?.joined().unicodeScalars.contains { range.contains($0.value) } ?? false
            }
            func sung(_ texts: [String], translations: [String]? = nil) -> [LyricLine] {
                texts.enumerated().map { LyricLine(startMs: $0.offset * 4000 + 1000, text: $0.element, translation: translations?[$0.offset]) }
            }
            let store = LyricsTranslations.shared
            // made-up lyrics: Spanish, an English and a Hindi translation of them, and Punjabi
            let es = ["Camino solo bajo las luces de la ciudad esta noche", "y cada calle recuerda las canciones que cantábamos",
                      "toma mi mano hasta que llegue la mañana", "éramos jóvenes y el verano nunca terminaba"]
            let en = ["I walk alone under the city lights tonight", "and every street remembers the songs we used to sing",
                      "hold my hand until the morning comes", "we were young and the summer never ended"]
            let hi = ["आज रात शहर की रोशनी में मैं अकेला चलता हूँ", "हर गली उन गानों को याद करती है जो हम गाते थे",
                      "सुबह होने तक मेरा हाथ थामे रखो", "हम जवान थे और गर्मियाँ कभी खत्म नहीं होती थीं"]
            let pa = ["ਅੱਜ ਰਾਤ ਸ਼ਹਿਰ ਦੀਆਂ ਰੌਸ਼ਨੀਆਂ ਵਿੱਚ ਮੈਂ ਇਕੱਲਾ ਤੁਰਦਾ ਹਾਂ", "ਹਰ ਗਲੀ ਉਹਨਾਂ ਗੀਤਾਂ ਨੂੰ ਯਾਦ ਕਰਦੀ ਹੈ ਜੋ ਅਸੀਂ ਗਾਉਂਦੇ ਸੀ",
                      "ਸਵੇਰ ਹੋਣ ਤੱਕ ਮੇਰਾ ਹੱਥ ਫੜੀ ਰੱਖੋ", "ਅਸੀਂ ਜਵਾਨ ਸੀ ਤੇ ਗਰਮੀਆਂ ਕਦੇ ਖ਼ਤਮ ਨਹੀਂ ਹੁੰਦੀਆਂ ਸਨ"]
            try? await Task.sleep(for: .seconds(3))

            // A. the rules
            check("System language (\"\", the default) is the Mac's own; a language chosen is that one; one no longer offered is the Mac's own",
                  LyricsTranslations.target("") == LyricsTranslations.code(for: Locale.current.language)
                      && LyricsTranslations.target("hi") == "hi" && LyricsTranslations.target("tlh") == LyricsTranslations.target(""))
            let names = LyricsTranslations.choices.map(\.name), ids = LyricsTranslations.choices.map(\.id)
            check("the languages offered: in the order of their own names, each once", names == names.sorted() && Set(ids).count == ids.count,
                  names.joined(separator: ", "))
            let codes = ["zh": "zh-CN", "zh-Hans": "zh-CN", "zh-CN": "zh-CN", "zh-Hant": "zh-TW", "zh-TW": "zh-TW", "zh-HK": "zh-TW",
                         "en-GB": "en", "pt-BR": "pt", "hi-IN": "hi"]
            let wrongCodes = codes.filter { LyricsTranslations.code(for: Locale.Language(identifier: $0.key)) != $0.value }
            check("this Mac's language as the server takes it: traditional Chinese zh-TW, simplified zh-CN, any other language alone", wrongCodes.isEmpty,
                  wrongCodes.map { "\($0.key) → \(LyricsTranslations.code(for: Locale.Language(identifier: $0.key)))" }.joined(separator: ", "))
            check("the uploader's translation is used only in the chosen language: English into English, not into Hindi",
                  LyricsTranslations.provided(sung(es, translations: en), in: "en") == en
                      && LyricsTranslations.provided(sung(es, translations: en), in: "hi") == nil
                      && LyricsTranslations.provided(sung(es, translations: en), in: LyricsTranslations.hinglish) == nil)
            check("…Hindi into Hindi, not into English", LyricsTranslations.provided(sung(es, translations: hi), in: "hi") == hi
                      && LyricsTranslations.provided(sung(es, translations: hi), in: "en") == nil)

            // B. Settings › Lyrics › Translate into: System language first, then the languages; the choice shows
            borrowDefaults(["translateInto", "lyricsTranslated", "nowPlayingPanel"])
            UserDefaults.standard.set("hi", forKey: "translateInto")
            if let main = NSApp.windows.first(where: { $0.isVisible && $0.styleMask.contains(.titled) }),
               let menu = NSApp.mainMenu?.items.first?.submenu, let index = menu.items.firstIndex(where: { $0.keyEquivalent == "," }) {
                menu.performActionForItem(at: index)
                try? await Task.sleep(for: .seconds(1.5))
                if let settings = NSApp.windows.first(where: { $0.isVisible && $0 !== main && $0.styleMask.contains(.titled) }) {
                    if let tab = settings.toolbar?.items.first(where: { $0.label == "Lyrics" }), let action = tab.action {
                        NSApp.sendAction(action, to: tab.target, from: tab)
                        try? await Task.sleep(for: .seconds(1.2))
                    }
                    check("Settings opens on Lyrics", settings.title == "Lyrics", settings.title)
                    // SwiftUI fills the menu's items only when it opens (CI, 17 Oct: one pop-up button, no items): what the
                    // button shows is read as VoiceOver reads it
                    let popUps = (settings.contentView?.superview).map { descendants(of: $0) }?.compactMap { $0 as? NSPopUpButton } ?? []
                    let shown = popUps.map { [$0.title, $0.accessibilityValue().map { "\($0)" } ?? "", $0.accessibilityLabel() ?? ""] }
                    if shown.allSatisfy({ $0.allSatisfy(\.isEmpty) }) {
                        skip("what Translate into shows", "\(popUps.count) pop-up buttons, none saying what it shows; the picture does")
                    } else {
                        check("Settings › Lyrics › Translate into shows the language chosen", shown.contains { $0.contains("हिन्दी") }, "\(shown)")
                    }
                    windowShot("translateinto-settings", of: settings)
                    settings.close()
                } else {
                    check("Settings opens", false)
                }
            }

            // C. Now Playing's translation follows the setting, kept per song and language
            UserDefaults.standard.set(NowPlayingPanel.lyrics.rawValue, forKey: "nowPlayingPanel")
            UserDefaults.standard.set(true, forKey: "lyricsTranslated")
            UserDefaults.standard.set("en", forKey: "translateInto")
            if !player.isMuted { player.toggleMute() }
            @MainActor func madeUp(_ name: String, _ found: [LyricLine]) -> Track {
                let listing = Listing(source: "jiosaavn", id: "selftest-translateinto-\(name)-\(UInt32.random(in: 0 ... .max))",
                                      title: "Made-Up \(name) Song", artists: ["Kai"], album: nil, duration: 200, popularity: nil, image: nil)
                let track = Track(best: listing, listings: [listing])
                lyrics.give(Lyrics(lyricsSource: "lrclib", synced: true, lines: found), notes: nil, for: track)
                return track
            }
            // the timed lines on screen, and whether they carry translations: a translation shows timed too (21 Oct), so
            // the timed view alone no longer tells the lyrics from their translation
            @MainActor func timedLines() -> [LyricLinesView] {
                NSApp.windows.compactMap { $0.contentView?.superview }.flatMap { descendants(of: $0) }.compactMap { $0 as? LyricLinesView }
            }
            @MainActor func translatedShown() -> Bool { timedLines().contains { $0.selfTestTranslated } }
            @MainActor func lyricsAlone() -> Bool { let lines = timedLines(); return !lines.isEmpty && lines.allSatisfy { !$0.selfTestTranslated } }
            let first = madeUp("Spanish", sung(es, translations: en))
            let firstIn = { (target: String) in LyricsTranslations.Key(song: first.id, target: target) }
            player.play([first])                                       // a made-up song: it cannot play, and stays the song
            player.showNowPlaying = true
            check("Spanish lyrics with the uploader's English, into English: that English under each line",
                  await until(10) { store.lines[firstIn("en")] == en && translatedShown() })
            windowShot("translateinto-provided-english")
            // another language: the lyrics alone until it is in
            UserDefaults.standard.set("es", forKey: "translateInto")
            check("…into Spanish, their own language: the lyrics themselves, nothing translated", await until(20) { lyricsAlone() }
                      && store.lines[firstIn("es")] == nil)
            // the first language back: kept, so there at once
            UserDefaults.standard.set("en", forKey: "translateInto")
            check("…English again: shown at once from what was kept", await until(1) { translatedShown() })

            // D. the server's translation, into the language chosen (it asks Google: the internet)
            let second = madeUp("Punjabi", sung(pa))
            let inEnglish = LyricsTranslations.Key(song: second.id, target: "en"), inHindi = LyricsTranslations.Key(song: second.id, target: "hi")
            player.play([second])
            check("Punjabi lyrics: on screen while their translation is on its way", await until(5) { !timedLines().isEmpty })
            _ = await until(20) { store.lines[inEnglish] != nil || store.failed.contains(inEnglish) }
            if let answered = store.lines[inEnglish] {
                report("translateinto: into English: “\(answered.first ?? "")”")
                check("…into English: English letters, none of Punjabi's", written(answered, in: 0x61...0x7A) && !written(answered, in: 0x0A00...0x0A7F))
                check("…under each line", await until(2) { translatedShown() })
                windowShot("translateinto-english")
                UserDefaults.standard.set("hi", forKey: "translateInto")
                _ = await until(20) { store.lines[inHindi] != nil || store.failed.contains(inHindi) }
                check("…Hindi chosen: translated again, into Devanagari", written(store.lines[inHindi], in: 0x0900...0x097F),
                      store.lines[inHindi]?.first ?? "nothing")
                check("…the English kept", store.lines[inEnglish] == answered)
                windowShot("translateinto-hindi")
            } else {
                skip("the server's translation", "Google did not answer this Mac")
                store.retry(inEnglish, for: second, sung(pa))
                check("…Try Again asks again", !store.failed.contains(inEnglish))
            }

            player.showNowPlaying = false
            returnDefaults()
            report("translateinto: \(failures == 0 ? "all checks pass" : "\(failures) FAILED")")
            NSApp.terminate(nil)
        }
    }
}
#endif
