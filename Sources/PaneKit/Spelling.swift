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
}
