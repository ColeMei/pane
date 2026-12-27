import Foundation
import PaneKit

/// The corpus of `typeset.test.ts`, so the page and an export of it cannot come to differ (279).
func runTypesetTests() {
    Check.suite("Typeset") {
        let corpus: [(String, String, String)] = [
            ("the picture", #""It's done" -- she said, and left... The new box is 3x wider"#, #"“It’s done” — she said, and left… The new box is 3× wider"#),
            ("single quotes", #"he said 'yes' and 'no'"#, #"he said ‘yes’ and ‘no’"#),
            ("a quote in a quote", #""he said 'yes'""#, #"“he said ‘yes’”"#),
            ("round markup", #"**"Hi"** and *'so'*"#, #"**“Hi”** and *‘so’*"#),
            ("markup inside", #""**Hi**" she said"#, #"“**Hi**” she said"#),
            ("in brackets", #"("a") ["b"]"#, #"(“a”) [“b”]"#),
            ("at a line's start", #"- "a""#, #"- “a”"#),
            ("round Chinese", #"他说"你好"的时候,"再见"。"#, #"他说“你好”的时候,“再见”。"#),
            ("single round Chinese", #"他说'你好'的"#, #"他说‘你好’的"#),
            ("one left open", #""so it goes"#, #"“so it goes"#),
            ("one closed from the line above", #"it goes" she said"#, #"it goes” she said"#),
            ("possessives", #"the dogs' bowl, James's, y'all'd've"#, #"the dogs’ bowl, James’s, y’all’d’ve"#),
            ("years", #"the '90s, the 1990's"#, #"the ’90s, the 1990’s"#),
            ("measures", #"a 6" pipe, 5'10" tall"#, #"a 6" pipe, 5'10" tall"#),
            ("a number closing a quote", #""room 6" is free"#, #"“room 6” is free"#),
            ("an escaped one", #"\"a\""#, #"\"a\""#),
            ("dashes that are not one", #"a--b --flag --- x -- y"#, #"a--b --flag --- x — y"#),
            ("a dash at the start", #"-- y"#, #"-- y"#),
            ("dots that are not three", #"a.. b.... c... d"#, #"a.. b.... c… d"#),
            ("times", #"3x 10x 2.5x 1920x1080 3x"#, #"3× 10× 2.5× 1920×1080 3×"#),
            ("an x that is not times", #"0x1F v3x 3xl x3 3x+1 ab3x_"#, #"0x1F v3x 3xl x3 3x+1 ab3x_"#),
        ]
        for (name, line, want) in corpus {
            Check.test(name + " (279)") {
                let chars = Array(line)
                let glyphs = Typeset.glyphs(in: chars)
                var out = "", i = 0
                while i < chars.count {
                    if let set = glyphs[i] { out += set.glyph; i += set.length } else { out.append(chars[i]); i += 1 }
                }
                Check.equal(out, want)
            }
        }
        Check.test("an exported page is set, and its code and addresses are not (279)") {
            Check.equal(MarkdownExport.body(from: "\"It's\" `\"a\"...` [\"b\"](http://x.com/a'b) http://x.com/3x and 3x"), "<p>“It’s” <code>&quot;a&quot;...</code> <a href=\"http://x.com/a'b\">“b”</a> http://x.com/3x and 3×</p>")
        }
    }
}
