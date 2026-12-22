import Foundation

/// Which languages a note is checked in, and what counts as wrong in all of them (255).
public enum Spelling {
    /// The user's own languages, in order, as the checker names them. Chinese and others it has no
    /// dictionary for are left out; it never flags their characters.
    ///
    /// Named rather than detected: automatic detection let "teh" through.
    public static func languages(preferred: [String], available: [String]) -> [String] {
        var picked: [String] = []
        for language in preferred {
            let parts = language.split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)
            guard let base = parts.first else { continue }
            let region = parts.last { $0.count == 2 && $0 == $0.uppercased() }
            let match = region.map { "\(base)_\($0)" }.flatMap { available.contains($0) ? $0 : nil }
                ?? (available.contains(base) ? base : available.first { $0.hasPrefix(base + "_") })
            // One dictionary a language: a second English would only add its own spellings' complaints.
            guard let match, !picked.contains(where: { $0.prefix(2) == match.prefix(2) }) else { continue }
            picked.append(match)
        }
        return Array(picked.prefix(3))
    }

    /// The ranges every language calls wrong, so someone who writes in two is not marked in both.
    public static func misspelled(
        in text: String, languages: [String], check: (String, String) -> [NSRange]
    ) -> [NSRange] {
        guard let first = languages.first else { return [] }
        var wrong = check(text, first)
        for language in languages.dropFirst() where !wrong.isEmpty {
            let also = Set(check(text, language).map { "\($0.location),\($0.length)" })
            wrong = wrong.filter { also.contains("\($0.location),\($0.length)") }
        }
        return wrong
    }

    /// Around `size` UTF-16 units each, cut at a line or a space. Chinese has neither, so there the
    /// cut moves back until no Latin word or emoji is split by it (262).
    public static func pieces(_ text: String, size: Int = 1_000) -> [(from: Int, text: String)] {
        let text = text as NSString
        var out: [(from: Int, text: String)] = []
        var at = 0
        while at < text.length {
            var end = min(at + size, text.length)
            if end < text.length {
                let space = text.rangeOfCharacter(
                    from: .whitespacesAndNewlines, options: .backwards,
                    range: NSRange(location: at, length: end - at)
                )
                if space.location != NSNotFound, space.location > at {
                    end = NSMaxRange(space)
                } else {
                    var cut = text.rangeOfComposedCharacterSequence(at: end).location
                    while cut > max(at, end - 60), inWord(text.character(at: cut - 1)), inWord(text.character(at: cut)) {
                        cut -= 1
                    }
                    if cut > max(at, end - 60) { end = cut }
                }
            }
            out.append((at, text.substring(with: NSRange(location: at, length: end - at))))
            at = end
        }
        return out
    }

    /// A Latin letter, a digit or an apostrophe.
    private static func inWord(_ unit: unichar) -> Bool {
        switch unit {
        case 0x27, 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0xC0...0x24F, 0x2019: return true
        default: return false
        }
    }
}
