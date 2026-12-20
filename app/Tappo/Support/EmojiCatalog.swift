import Foundation

/// The emoji the picker offers, in categories, with Italian names for search.
///
/// The list and the names come from macOS itself (the Italian emoji names it
/// uses for VoiceOver and search), read once at first use: nothing of Apple's
/// is bundled with Tappo. Where that file is missing, the Unicode emoji are
/// listed with their English names.
enum EmojiCatalog {
    struct Category: Identifiable {
        let id: String
        let title: String
        let symbol: String
        let emoji: [String]
    }

    static let categories: [Category] = build()

    /// Lowercased search text per emoji: Italian name, then English name.
    static private(set) var names: [String: String] = [:]

    static func search(_ query: String) -> [String] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return [] }
        let words = q.split(separator: " ")
        return categories.flatMap(\.emoji).filter { emoji in
            guard let name = names[emoji] else { return false }
            return words.allSatisfy { name.contains($0) }
        }
    }

    // MARK: - Recents

    private static let recentsKey = "emoji.recents"

    static var recents: [String] {
        UserDefaults.standard.stringArray(forKey: recentsKey) ?? ["👍", "❤️", "😂", "😮", "😢", "🙏"]
    }

    static func used(_ emoji: String) {
        var list = recents.filter { $0 != emoji }
        list.insert(emoji, at: 0)
        UserDefaults.standard.set(Array(list.prefix(32)), forKey: recentsKey)
    }

    // MARK: - Building

    private static let systemNames =
        "/System/Library/PrivateFrameworks/CoreEmoji.framework/Versions/A/Resources/it.lproj/AppleName.strings"

    private static func build() -> [Category] {
        var italian: [String: String] = [:]
        if let dict = NSDictionary(contentsOfFile: systemNames) as? [String: String] {
            italian = dict
        }
        var all = Set(italian.keys)
        if all.isEmpty {
            // Fallback: single-scalar emoji shown as emoji by default.
            for range in [0x2190...0x2BFF, 0x1F000...0x1FAFF] {
                for value in range {
                    if let scalar = Unicode.Scalar(value), scalar.properties.isEmojiPresentation {
                        all.insert(String(scalar))
                    }
                }
            }
        }
        var lookup: [String: String] = [:]
        for emoji in all {
            let english = emoji.unicodeScalars.compactMap { $0.properties.name }.joined(separator: " ")
            lookup[emoji] = ((italian[emoji] ?? "") + " " + english).lowercased()
        }
        names = lookup

        var buckets: [String: [String]] = [:]
        for emoji in all {
            buckets[group(of: emoji), default: []].append(emoji)
        }
        let order: [(String, String, String)] = [
            ("faces", "Faccine", "face.smiling"),
            ("people", "Persone", "person"),
            ("nature", "Animali e natura", "leaf"),
            ("food", "Cibo e bevande", "fork.knife"),
            ("activity", "Attività", "soccerball"),
            ("travel", "Viaggi e luoghi", "car"),
            ("objects", "Oggetti", "lightbulb"),
            ("symbols", "Simboli", "heart"),
            ("flags", "Bandiere", "flag"),
        ]
        return order.compactMap { id, title, symbol in
            guard let list = buckets[id], !list.isEmpty else { return nil }
            return Category(id: id, title: title, symbol: symbol, emoji: list.sorted(by: codeOrder))
        }
    }

    /// Code point order, with the 😀 block first and the older symbols
    /// (☺️ ❤️ ☀️…) after the newer emoji, as pickers usually show them.
    private static func codeOrder(_ a: String, _ b: String) -> Bool {
        func key(_ s: String) -> [UInt32] {
            s.unicodeScalars.map { v in
                let v = v.value
                if (0x1F600...0x1F64F).contains(v) { return v - 0x1F600 + 0x100 }
                if (0x1F440...0x1F4AA).contains(v) { return v - 0x1F440 + 0x1000 }  // hands, people
                if (0x1F400...0x1F43F).contains(v) { return v - 0x1F400 + 0x2000 }  // animals
                return v < 0x10000 ? v + 0x200000 : v
            }
        }
        let x = key(a), y = key(b)
        return x.lexicographicallyPrecedes(y)
    }

    /// Category by the first code point: Unicode keeps related emoji in
    /// blocks, which is close enough to the usual picker groups.
    private static func group(of emoji: String) -> String {
        let scalars = emoji.unicodeScalars.map(\.value)
        guard let v = scalars.first else { return "symbols" }
        if (0x1F1E6...0x1F1FF).contains(v) || v == 0x1F3F4 || v == 0x1F3C1 || v == 0x1F6A9 || v == 0x1F38C
            || (v == 0x1F3F3 && scalars.count > 1) { return "flags" }
        if scalars.contains(0x200D), scalars.contains(where: { [0x1F468, 0x1F469, 0x1F9D1, 0x1F466, 0x1F467].contains($0) }) {
            return "people"
        }
        switch v {
        case 0x1F600...0x1F64F, 0x1F910...0x1F92F, 0x1F970...0x1F97A, 0x1F9D0, 0x1FAE0...0x1FAEF,
             0x263A, 0x2639, 0x1F47B...0x1F47F, 0x1F480, 0x1F4A9, 0x1F921, 0x1F608, 0x1F47D, 0x1F916,
             0x1F648...0x1F64A, 0x1F63A...0x1F640, 0x1F48B...0x1F48C, 0x1F493...0x1F49F, 0x2764, 0x1F5A4,
             0x1F90D...0x1F90F, 0x1FA75...0x1FA77, 0x1F4A2...0x1F4AB:
            return "faces"
        case 0x1F440...0x1F450, 0x1F464...0x1F487, 0x1F48D...0x1F492, 0x1F4AA, 0x1F574...0x1F57A, 0x1F590...0x1F596,
             0x1F6B4...0x1F6B6, 0x1F6C0, 0x1F6CC, 0x1F918...0x1F91F, 0x1F926, 0x1F930...0x1F93E,
             0x1F9B0...0x1F9BB, 0x1F9CD...0x1F9DF, 0x1FAC2...0x1FAC5, 0x1FAF0...0x1FAF8, 0x261D, 0x26F9,
             0x270A...0x270D, 0x1F9E0, 0x1FAC0...0x1FAC1, 0x1F3C2...0x1F3C4, 0x1F3C7, 0x1F3CA...0x1F3CC,
             0x1F6A3, 0x1F935...0x1F93E, 0x1F9E5...0x1F9E6, 0x1F451...0x1F463, 0x1F97B...0x1F97F,
             0x1F9E2, 0x1FA70...0x1FA74, 0x1FA7B...0x1FA7C, 0x1F453...0x1F45F:
            return "people"
        case 0x1F330...0x1F344, 0x1F400...0x1F43F, 0x1F98A...0x1F9AF, 0x1F980...0x1F989, 0x1F340...0x1F344,
             0x1F490, 0x1F4AE, 0x1F338...0x1F33F, 0x1FAB0...0x1FABF, 0x1F577...0x1F578, 0x1F54A,
             0x1F311...0x1F31F, 0x2600...0x2604, 0x26C4...0x26C8, 0x2601, 0x2614, 0x26A1, 0x2744,
             0x1F300...0x1F30F, 0x1F320...0x1F32C, 0x1F4A7, 0x1F525, 0x1F308, 0x1F31A...0x1F31E, 0x2B50:
            return "nature"
        case 0x1F345...0x1F37F, 0x1F950...0x1F96F, 0x1F9C0...0x1F9CB, 0x1F32D...0x1F32F, 0x1FAD0...0x1FADF,
             0x2615, 0x1F942...0x1F94F:
            return "food"
        case 0x1F380...0x1F393, 0x1F3A0...0x1F3CF, 0x1F3D0...0x1F3D3, 0x1F3F8...0x1F3F9, 0x1F93A...0x1F94F,
             0x1F94C, 0x1F9E9, 0x1F9F5...0x1F9F6, 0x1FA80...0x1FA8F, 0x26BD...0x26BE, 0x26F3, 0x26F8, 0x1F3AE,
             0x265F, 0x2660...0x2667, 0x1F0CF, 0x1F004, 0x1F3B0...0x1F3BF, 0x1FA70:
            return "activity"
        case 0x1F680...0x1F6FF, 0x1F3D4...0x1F3F0, 0x1F5FA...0x1F5FF, 0x26E9...0x26FD, 0x2708, 0x2693,
             0x1F301...0x1F307, 0x1F309, 0x1F30A...0x1F30C, 0x1F3A1...0x1F3A2, 0x1F488, 0x1F492, 0x1F6DD...0x1F6DF,
             0x1F6E0...0x1F6FC, 0x1FA82, 0x1F6F8, 0x26F4...0x26F5, 0x1F3CD...0x1F3CE, 0x1F69A:
            return "travel"
        case 0x1F4A0...0x1F4FF, 0x1F500...0x1F53D, 0x1F549...0x1F5A7, 0x1F5B1...0x1F5F9, 0x231A...0x231B,
             0x23F0...0x23F3, 0x2328, 0x260E, 0x2702, 0x2709, 0x270F, 0x2712, 0x1F9F0...0x1F9FF, 0x1FA90...0x1FAAF,
             0x1F381...0x1F38A, 0x1F3A5...0x1F3AC, 0x1F3B5...0x1F3BC, 0x1F451...0x1F452, 0x1F484...0x1F485,
             0x1F48E, 0x1F6CD...0x1F6D2, 0x1F9AF, 0x1F9F4, 0x2692...0x2697, 0x2699, 0x26B0...0x26B1, 0x26CF...0x26D1,
             0x26D3, 0x1FA78...0x1FA7A, 0x1F9EA...0x1F9EF:
            return "objects"
        default:
            return "symbols"
        }
    }
}

/// What the composer offers while typing: the emoji for a smiley like :)
/// or <3, or emoji by name after ":" and two letters (":ride", ":heart").
enum EmojiSuggestions {
    static let smileys: [String: String] = [
        ":)": "🙂", ":-)": "🙂", "(:": "🙂", ":D": "😃", ":-D": "😃", "xD": "😆", "XD": "😆",
        ":(": "🙁", ":-(": "🙁", ":'(": "😢", ";)": "😉", ";-)": "😉", ":P": "😛", ":p": "😛",
        ":-P": "😛", ";P": "😜", ":o": "😮", ":O": "😮", ":-o": "😮", ":-O": "😮", "<3": "❤️",
        "</3": "💔", ":*": "😘", ":-*": "😘", ":|": "😐", ":-|": "😐", ":/": "😕", ":-/": "😕",
        "B)": "😎", "8)": "😎", ":@": "😠", ">:(": "😠", "^^": "😊", "^_^": "😊", "-_-": "😑",
        "o.O": "😳", "O.o": "😳", ":$": "😳", "<3<3": "😍",
    ]

    /// The last word of the text, when the cursor is right after it.
    static func token(_ text: String) -> String? {
        guard let last = text.last, !last.isWhitespace else { return nil }
        let start = text.lastIndex(where: \.isWhitespace).map { text.index(after: $0) } ?? text.startIndex
        return String(text[start...])
    }

    static func suggestions(for text: String) -> [String] {
        guard let token = token(text) else { return [] }
        if let emoji = smileys[token] { return [emoji] }
        guard token.hasPrefix(":"), token.count >= 3 else { return [] }
        let name = token.dropFirst()
        guard name.allSatisfy(\.isLetter) else { return [] }
        return Array(EmojiCatalog.search(String(name)).prefix(8))
    }

    /// The text with its last word replaced by `emoji`.
    static func apply(_ emoji: String, to text: String) -> String {
        guard let token = token(text) else { return text + emoji }
        return String(text.dropLast(token.count)) + emoji
    }
}
