import Foundation

/// What is typed plain and drawn set: quotes, ` -- `, `...` and the `x` of `3x` (279).
///
/// A port of `Editor/src/typeset.ts`, rule for rule, so an exported page reads as the pane does (37).
public enum Typeset {
    /// The glyph that stands at each offset, and how many characters it replaces.
    public static func glyphs(in line: [Character], skip: (Int) -> Bool = { _ in false }) -> [Int: (length: Int, glyph: String)] {
        var found: [Int: (length: Int, glyph: String)] = [:]
        func at(_ k: Int) -> Character? { line.indices.contains(k) ? line[k] : nil }
        func beside(_ k: Int, _ step: Int) -> Character? {
            var k = k + step
            while let c = at(k), "*_~=".contains(c) { k += step }
            return at(k)
        }
        var open: [Character: Bool] = [:]

        for i in line.indices {
            let c = line[i]
            guard at(i - 1) != "\\", "\"'-.x".contains(c), !skip(i) else { continue }

            switch c {
            case "\"", "'":
                let before = beside(i, -1), after = beside(i, 1)
                let starts = before.map { $0.isWhitespace || "([{“‘—–-/（「『【《".contains($0) } ?? true
                let ends = after.map(isCloser) ?? true
                let opens: Bool
                if c == "'", let before, before.isLetter, !isCJK(before) {
                    opens = false
                } else if before.map(isDigit) == true, open[c] != true {
                    if c == "\"" || after?.isLetter != true { continue }
                    opens = false
                } else if c == "'", starts, after.map(isDigit) == true {
                    opens = false
                } else if starts, !ends {
                    opens = true
                } else if ends, !starts {
                    opens = false
                } else {
                    opens = open[c] != true
                }
                if opens || ends || before.map(isCJK) == true || after.map(isCJK) == true { open[c] = opens }
                found[i] = (1, c == "\"" ? (opens ? "“" : "”") : (opens ? "‘" : "’"))
            case "-":
                if at(i - 1) == " ", at(i + 1) == "-", at(i + 2) == " " { found[i] = (2, "—") }
            case ".":
                if at(i - 1) != ".", at(i + 1) == ".", at(i + 2) == ".", at(i + 3) != "." { found[i] = (3, "…") }
            default:
                var k = i - 1
                while let d = at(k), isDigit(d) { k -= 1 }
                guard k < i - 1, line[k + 1] != "0" else { continue }
                if let b = at(k), b.isLetter || b == "_" { continue }
                if let a = at(i + 1), !a.isWhitespace, !isDigit(a), !isHan(a) { continue }
                found[i] = (1, "×")
            }
        }
        return found
    }

    /// Code, addresses and tags: what stays as typed.
    static func literal(in line: [Character]) -> Set<Int> {
        let text = String(line)
        var found = Set<Int>()
        for pattern in ["`[^`]*`", "\\]\\([^)]*\\)", "<[^>]*>", "\\S*(?:://|www\\.)\\S*"] {
            var from = text.startIndex
            while let r = text.range(of: pattern, options: .regularExpression, range: from..<text.endIndex), !r.isEmpty {
                let start = text.distance(from: text.startIndex, to: r.lowerBound)
                found.formUnion(start..<(start + text.distance(from: r.lowerBound, to: r.upperBound)))
                from = r.upperBound
            }
        }
        return found
    }

    private static func isDigit(_ c: Character) -> Bool { ("0"..."9").contains(c) }
    private static func isCloser(_ c: Character) -> Bool { c.isWhitespace || c.isPunctuation }
    private static func isHan(_ c: Character) -> Bool {
        c.unicodeScalars.first.map { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) || (0x20000...0x3FFFF).contains($0.value) } ?? false
    }
    private static func isCJK(_ c: Character) -> Bool {
        isHan(c) || (c.unicodeScalars.first.map { (0x3000...0x30FF).contains($0.value) || (0xFF00...0xFFEF).contains($0.value) } ?? false)
    }
}
