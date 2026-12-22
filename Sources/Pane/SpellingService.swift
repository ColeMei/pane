import AppKit
import PaneKit

/// macOS's own spell checker, asked about the text on screen (255).
///
/// Made on the first check, so with the setting off `NSSpellChecker` is never touched. Synchronous
/// calls on purpose: `requestChecking` ignores the language it is given and misses what this finds.
@MainActor
final class SpellingService {
    private let checker = NSSpellChecker.shared
    private lazy var languages = Spelling.languages(
        preferred: Locale.preferredLanguages, available: checker.availableLanguages
    )
    private var current = 0

    /// Checks a piece at a time and lets the run loop in between, so a key pressed meanwhile waits for
    /// a few milliseconds and not for the whole screen. A newer request ends an older one.
    func check(_ chunks: [(from: Int, text: String)], reply: @escaping @MainActor ([[Int]]) -> Void) {
        current += 1
        next(Self.pieces(chunks)[...], request: current, found: [], reply: reply)
    }

    private func next(
        _ pieces: ArraySlice<(from: Int, text: String)>, request: Int, found: [[Int]],
        reply: @escaping @MainActor ([[Int]]) -> Void
    ) {
        guard request == current else { return }
        guard let piece = pieces.first else { return reply(found) }
        let wrong = Spelling.misspelled(in: piece.text, languages: languages, check: misspelled)
        let all = found + wrong.map { [piece.from + $0.location, piece.from + NSMaxRange($0)] }
        DispatchQueue.main.async { [weak self] in
            self?.next(pieces.dropFirst(), request: request, found: all, reply: reply)
        }
    }

    private func misspelled(_ text: String, _ language: String) -> [NSRange] {
        let length = (text as NSString).length
        var found: [NSRange] = []
        var at = 0
        while at < length {
            let range = checker.checkSpelling(
                of: text, startingAt: at, language: language, wrap: false,
                inSpellDocumentWithTag: 0, wordCount: nil
            )
            guard range.length > 0, range.location != NSNotFound, range.location >= at else { break }
            found.append(range)
            at = NSMaxRange(range)
        }
        return found
    }

    func suggestions(for word: String) -> [String] {
        guard !word.isEmpty else { return [] }
        let range = NSRange(location: 0, length: (word as NSString).length)
        for language in languages {
            let guesses = checker.guesses(
                forWordRange: range, in: word, language: language, inSpellDocumentWithTag: 0
            ) ?? []
            if !guesses.isEmpty { return Array(guesses.prefix(3)) }
        }
        return []
    }

    func learn(_ word: String) {
        checker.learnWord(word)
    }

    /// Around 1,000 characters each, cut at a line or a space.
    private static func pieces(_ chunks: [(from: Int, text: String)]) -> [(from: Int, text: String)] {
        chunks.flatMap { chunk -> [(from: Int, text: String)] in
            let text = chunk.text as NSString
            var out: [(from: Int, text: String)] = []
            var at = 0
            while at < text.length {
                var end = min(at + 1_000, text.length)
                if end < text.length {
                    let space = text.rangeOfCharacter(
                        from: .whitespacesAndNewlines, options: .backwards,
                        range: NSRange(location: at, length: end - at)
                    )
                    if space.location != NSNotFound, space.location > at { end = NSMaxRange(space) }
                }
                out.append((chunk.from + at, text.substring(with: NSRange(location: at, length: end - at))))
                at = end
            }
            return out
        }
    }
}
