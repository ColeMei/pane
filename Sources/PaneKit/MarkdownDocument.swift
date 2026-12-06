import Foundation

/// Reading a note's text the way the UI needs it: a title for the switcher row, a first line of body
/// for the row beneath it, and one canonical trailing newline.
///
/// Nothing here rewrites the middle of a document. The byte-for-byte bar (decision 10) means the only
/// transformation Pane is allowed to apply to a file it did not just receive from the editor is the
/// trailing-newline normalisation below — and that one is applied on *load*, so a file that arrives
/// with zero or three trailing newlines is corrected once and never generates a phantom diff again.
public enum MarkdownDocument {

    // MARK: - Normalisation

    /// Exactly one trailing newline, applied when a file is read.
    ///
    /// Interior bytes are untouched, including CRLF line endings: a file authored on Windows keeps
    /// its `\r\n` runs, because rewriting them would put a whole-file diff in front of the user the
    /// first time they open the note, which is precisely what the byte-for-byte bar forbids.
    /// Works in unicode scalars rather than characters on purpose: Swift treats `\r\n` as a *single*
    /// `Character`, so a character-level `hasSuffix("\n")` returns false for a CRLF file and the
    /// normalisation would silently append a second newline to every Windows-authored note.
    public static func normalizeTrailingNewline(_ text: String) -> String {
        let scalars = text.unicodeScalars
        var end = scalars.endIndex
        while end > scalars.startIndex {
            let prev = scalars.index(before: end)
            guard scalars[prev] == "\n" || scalars[prev] == "\r" else { break }
            end = prev
        }
        guard end > scalars.startIndex else { return "" }
        return String(String.UnicodeScalarView(scalars[scalars.startIndex..<end])) + "\n"
    }

    // MARK: - Title and preview

    /// Maximum stored characters for `NoteIndex` titles and previews (224, PLAN-0.8.0 D7).
    /// Keeps long single-paragraph notes from pinning kilobytes of summary text per note in RAM.
    public static let summaryLimit = 200

    /// The note's title: its first non-blank line, stripped of the markdown that decorates it.
    ///
    /// The title is a *view* of the first line, never a stored field — editing it changes the file
    /// and nothing else, and in particular never renames the file (decision 2).
    public static func title(of text: String, maxLength: Int? = nil) -> String {
        guard let line = firstNonBlankLine(of: text, startingAfter: nil) else { return "" }
        return displayText(of: line.content, maxLength: maxLength)
    }

    /// The first line of body text — what the switcher shows under the title.
    ///
    /// The design is explicit that this row is *time · first line of body*, never a character count:
    /// a vault with two notes both called "8-11 - 2" is only navigable if the second line says what
    /// is actually in them.
    public static func bodyPreview(of text: String, maxLength: Int? = nil) -> String {
        guard let title = firstNonBlankLine(of: text, startingAfter: nil) else { return "" }
        guard let body = firstNonBlankLine(of: text, startingAfter: title.endIndex) else { return "" }
        return displayText(of: body.content, maxLength: maxLength)
    }

    /// Title and preview in one pass, bounded to `maxLength` characters each (224).
    public static func summary(
        of text: String,
        maxLength: Int = summaryLimit
    ) -> (title: String, preview: String) {
        guard let titleLine = firstNonBlankLine(of: text, startingAfter: nil) else { return ("", "") }
        let title = displayText(of: titleLine.content, maxLength: maxLength)
        guard let bodyLine = firstNonBlankLine(of: text, startingAfter: titleLine.endIndex) else {
            return (title, "")
        }
        return (title, displayText(of: bodyLine.content, maxLength: maxLength))
    }

    // MARK: - Internals

    private struct Line {
        let content: Substring
        let endIndex: String.Index
    }

    /// Scans forward for the next line with something on it. Stops at the first hit rather than
    /// splitting the whole document — a 3,000-word note should not be fully tokenised to draw one
    /// switcher row.
    private static func firstNonBlankLine(of text: String, startingAfter: String.Index?) -> Line? {
        var i = startingAfter ?? text.startIndex
        while i < text.endIndex {
            // `isNewline` rather than a literal "\n": it matches the single `\r\n` grapheme a CRLF
            // file produces, which a search for "\n" would walk straight past.
            let lineEnd = text[i...].firstIndex(where: \.isNewline) ?? text.endIndex
            let raw = text[i..<lineEnd]
            let next = lineEnd < text.endIndex ? text.index(after: lineEnd) : text.endIndex
            if !raw.allSatisfy({ $0.isWhitespace }) {
                return Line(content: raw, endIndex: next)
            }
            if next == i { break }
            i = next
        }
        return nil
    }

    /// Strips the markdown that would otherwise leak into a plain-text row: heading hashes, list
    /// bullets and numbers, task checkboxes, blockquote arrows, and inline emphasis/code markers.
    ///
    /// This is presentation only. It never touches the buffer, and the stripped form is never
    /// written anywhere — the file keeps every character the user typed.
    static func displayText(of line: Substring, maxLength: Int? = nil) -> String {
        var s = Substring(line)

        // Leading block markers, in the order they can legally nest: `> ` quotes, then a list
        // marker, then a task checkbox.
        while s.first == ">" {
            s = s.dropFirst()
            s = dropLeadingSpaces(s)
        }

        s = dropLeadingSpaces(s)

        if s.first == "#" {
            let hashes = s.prefix(while: { $0 == "#" })
            // ATX headings need whitespace after the hashes; `#hashtag` is not a heading.
            let rest = s.dropFirst(hashes.count)
            if hashes.count <= 6, rest.first == " " || rest.isEmpty {
                s = dropLeadingSpaces(rest)
                while s.last == "#" { s = s.dropLast() }   // closed ATX form: `## Title ##`
                s = dropTrailingSpaces(s)
            }
        } else if let marker = leadingListMarker(s) {
            s = dropLeadingSpaces(s.dropFirst(marker))
            // Task list checkbox, checked or not.
            if s.first == "[", s.count >= 3 {
                let box = s.prefix(3)
                let inner = box[box.index(after: box.startIndex)]
                if box.last == "]", inner == " " || inner == "x" || inner == "X" {
                    s = dropLeadingSpaces(s.dropFirst(3))
                }
            }
        }

        return stripInlineMarkers(s, maxLength: maxLength)
    }

    private static func dropLeadingSpaces(_ s: Substring) -> Substring {
        var s = s
        while s.first == " " || s.first == "\t" { s = s.dropFirst() }
        return s
    }

    private static func dropTrailingSpaces(_ s: Substring) -> Substring {
        var s = s
        while s.last == " " || s.last == "\t" { s = s.dropLast() }
        return s
    }

    /// Length of a leading `- `, `* `, `+ ` or `1. ` / `1) ` marker, or nil if there isn't one.
    private static func leadingListMarker(_ s: Substring) -> Int? {
        if let f = s.first, f == "-" || f == "*" || f == "+" {
            let rest = s.dropFirst()
            if rest.first == " " || rest.isEmpty {
                // A line of only dashes is a horizontal rule, not a bullet.
                return s.allSatisfy({ $0 == f || $0 == " " }) ? nil : 1
            }
            return nil
        }
        let digits = s.prefix(while: \.isNumber)
        if !digits.isEmpty, digits.count <= 9 {
            let after = s.dropFirst(digits.count)
            if let d = after.first, d == "." || d == ")" {
                let rest = after.dropFirst()
                if rest.first == " " || rest.isEmpty { return digits.count + 1 }
            }
        }
        return nil
    }

    /// Removes emphasis, strike, inline-code and link syntax so a row reads as prose.
    ///
    /// Streams over `Substring` indices without allocating `[Character]` and stops once `maxLength`
    /// display characters have been emitted so a long single-line note never allocates or retains a
    /// multi-kilobyte summary (224).
    private static func stripInlineMarkers(_ s: Substring, maxLength: Int?) -> String {
        if let maxLength, maxLength <= 0 { return "" }
        var out = ""
        if let maxLength {
            out.reserveCapacity(min(s.utf8.count, maxLength))
        } else {
            out.reserveCapacity(s.utf8.count)
        }

        var emitted = 0
        var leading = true
        var i = s.startIndex
        let end = s.endIndex

        func appendChar(_ c: Character) -> Bool {
            if leading {
                if c.isWhitespace { return false }
                leading = false
            }
            if let limit = maxLength, emitted >= limit { return true }
            out.append(c)
            emitted += 1
            return false
        }

        while i < end {
            if let limit = maxLength, emitted >= limit { break }
            let c = s[i]
            switch c {
            case "\\":
                let next = s.index(after: i)
                if next < end {
                    // Escaped punctuation: keep the character, drop the backslash.
                    if appendChar(s[next]) { break }
                    i = s.index(after: next)
                    continue
                }
                if appendChar(c) { break }
                i = next
            case "*", "_", "`", "~":
                // Runs of emphasis markers vanish entirely.
                repeat {
                    i = s.index(after: i)
                } while i < end && s[i] == c
                continue
            case "[":
                // `[label](target)` and `![alt](target)` collapse to the label.
                if let close = matchingBracket(s, from: i) {
                    let afterClose = s.index(after: close)
                    if afterClose < end, s[afterClose] == "(" {
                        var depth = 1
                        var j = s.index(after: afterClose)
                        while j < end, depth > 0 {
                            if s[j] == "(" { depth += 1 }
                            else if s[j] == ")" { depth -= 1 }
                            j = s.index(after: j)
                        }
                        if out.hasSuffix("!") {
                            out.removeLast()
                            emitted -= 1
                            if out.isEmpty { leading = true }
                        }
                        let label = s[s.index(after: i)..<close]
                        let remaining = maxLength.map { max(0, $0 - emitted) }
                        let strippedLabel = stripInlineMarkers(label, maxLength: remaining)
                        for lc in strippedLabel {
                            if appendChar(lc) { break }
                        }
                        i = j
                        continue
                    }
                }
                if appendChar(c) { break }
                i = s.index(after: i)
            default:
                if appendChar(c) { break }
                i = s.index(after: i)
            }
        }

        while out.last?.isWhitespace == true {
            out.removeLast()
        }
        return out
    }

    private static func matchingBracket(_ s: Substring, from start: String.Index) -> String.Index? {
        var depth = 0
        var i = start
        while i < s.endIndex {
            if s[i] == "[" { depth += 1 }
            else if s[i] == "]" {
                depth -= 1
                if depth == 0 { return i }
            }
            i = s.index(after: i)
        }
        return nil
    }
}
