import Foundation

/// The search's word rule, as the server has it (backend services/matching.py: normalise, found, words_of), for a search
/// without the server: the songs you have that it finds are the ones the server would (#26). Foundation has NFKD and
/// the combining classes, so a title reads here exactly as there.
enum Matching {
    /// A typed word this long or longer also matches a word this alike: a ratio from 0 to 100, rapidfuzz's (the
    /// server's TYPO_MIN_LENGTH and TYPO_SIMILARITY, #25). Shorter words must be as typed.
    static let typoMinLength = 4, typoSimilarity = 85
    /// The word being typed also matches a longer word it starts, from this many letters (the server's PREFIX_MIN_LENGTH).
    static let prefixMinLength = 2

    /// `text` as the server compares it: lower case, NFKD, every mark of a nonzero combining class dropped, anything
    /// else that is not a letter or a digit a space, single spaces.
    static func normalise(_ text: String) -> String {
        var kept = String.UnicodeScalarView()
        for scalar in text.lowercased().decomposedStringWithCompatibilityMapping.unicodeScalars
        where scalar.properties.canonicalCombiningClass == .notReordered {
            kept.append(isLetterOrDigit(scalar) ? scalar : " ")
        }
        return String(kept).split(separator: " ").joined(separator: " ")
    }

    /// The words `found` looks among: a title's and its artists' (or any names'), normalised, each once.
    static func words(of names: [String]) -> Set<String> {
        Set(normalise(names.joined(separator: " ")).split(separator: " ").map(String.init))
    }

    /// Whether a typed word is among `have`: as typed, or, for `typoMinLength` letters or more, as a word
    /// `typoSimilarity` alike.
    static func found(_ word: String, in have: Set<String>) -> Bool {
        have.contains(word) || (word.unicodeScalars.count >= typoMinLength && have.contains { alike(word, $0) })
    }

    /// The songs among `mine` that a search for `query` finds as yours, each once, in the order given: those with a copy
    /// that holds every typed word as `found` takes it, the last word also as the start of one, as it may be half typed
    /// (the server's library.matching_songs).
    static func songs(matching query: String, in mine: [Track]) -> [Track] {
        let typed = normalise(query).split(separator: " ").map(String.init)
        guard let last = typed.last else { return [] }
        let copies = mine.map { $0.listings.map(wordsOfCopy) }          // first: `known` then holds all their words
        // for each typed word the words that would do, found once among all known ones, not again for every song
        let wanted: [Set<String>] = Set(typed).map { word in
            var would: Set<String> = [word]
            if word.unicodeScalars.count >= typoMinLength { would.formUnion(known.filter { alike(word, $0) }) }
            if word == last && word.unicodeScalars.count >= prefixMinLength { would.formUnion(known.filter { $0.hasPrefix(word) }) }
            return would
        }
        var songs: [Track] = []
        var listed: Set<String> = []        // the copies of the songs found: a song in Downloads and Liked Songs is listed once
        for (song, words) in zip(mine, copies) where !song.listings.contains(where: { listed.contains($0.key) }) {
            if words.contains(where: { have in wanted.allSatisfy { !$0.isDisjoint(with: have) } }) {
                songs.append(song)
                listed.formUnion(song.listings.map(\.key))
            }
        }
        return songs
    }

    /// Each copy's words, worked out once: Search matches as you type, and reading 1,200 songs afresh cost 30-55 ms a
    /// keystroke (17 Dec).
    private static var copyWords: [String: Set<String>] = [:]
    private static var known: Set<String> = []        // every word in copyWords

    private static func wordsOfCopy(_ copy: Listing) -> Set<String> {
        let key = "\(copy.key)\t\(copy.title)"
        if let known = copyWords[key] { return known }
        let made = words(of: [copy.title] + copy.artists)
        copyWords[key] = made
        known.formUnion(made)
        return made
    }

    /// The server's answer under `mine`, your songs already on screen, which stay where they are: a row never moves from
    /// under a click. A row of `mine` the answer holds too is shown as the answer has it (it may know more copies); then
    /// come the answer's other songs of yours (its first `yours`), then the rest.
    static func under(_ mine: [Track], answer: [Track], yours: Int) -> (songs: [Track], yours: Int) {
        var answered: [String: Track] = [:]
        for song in answer { for copy in song.listings { answered[copy.key] = song } }
        var songs: [Track] = [], taken: Set<String> = []
        func add(_ song: Track) -> Bool {
            guard !song.listings.contains(where: { taken.contains($0.key) }) else { return false }
            taken.formUnion(song.listings.map(\.key))
            songs.append(song)
            return true
        }
        for song in mine { _ = add(song.listings.lazy.compactMap { answered[$0.key] }.first ?? song) }
        var own = songs.count
        for (place, song) in answer.enumerated() {
            if add(song), place < yours { own += 1 }
        }
        return (songs, own)
    }

    /// Python's isalnum: a letter of any kind or a number of any kind.
    private static func isLetterOrDigit(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber: true
        default: false
        }
    }

    /// rapidfuzz's ratio of two words is at least `typoSimilarity`: 200 times their longest common subsequence over
    /// both lengths, in whole numbers (the server's floats agree, 85.0 included).
    private static func alike(_ a: String, _ b: String) -> Bool {
        let n = a.unicodeScalars.count, m = b.unicodeScalars.count
        let both = n + m
        guard 200 * min(n, m) >= typoSimilarity * both else { return false }   // lengths too far apart
        let x = Array(a.unicodeScalars), y = Array(b.unicodeScalars)
        var previous = [Int](repeating: 0, count: y.count + 1)
        for c in x {
            var row = [Int](repeating: 0, count: y.count + 1)
            for j in y.indices { row[j + 1] = c == y[j] ? previous[j] + 1 : max(previous[j + 1], row[j]) }
            previous = row
        }
        return 200 * previous[y.count] >= typoSimilarity * both
    }
}
