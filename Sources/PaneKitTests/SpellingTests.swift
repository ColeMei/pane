import Foundation
import PaneKit

func runSpellingTests() {
    Check.suite("Spelling") {
        let available = ["en_AU", "en_GB", "en", "ar", "fr", "de", "pt_BR"]
        func pick(_ preferred: String...) -> [String] { Spelling.languages(preferred: preferred, available: available) }

        Check.test("notes are checked in the user's own languages (255)") {
            Check.equal(pick("en-AU", "zh-Hans-AU"), ["en_AU"], "Chinese has no dictionary and needs none")
            Check.equal(pick("en-US", "fr-FR"), ["en", "fr"], "a region without its own falls back")
            Check.equal(pick("en-AU", "en-GB"), ["en_AU"], "one English is enough")
            Check.equal(pick("pt-PT"), ["pt_BR"], "the language's only dictionary beats none")
            Check.equal(pick("zh-Hans-CN"), [], "nothing to check in, so nothing is marked")
        }

        Check.test("a word right in either language is right (255)") {
            let wrong = ["en": ["bonjour", "teh"], "fr": ["hello", "teh"]]
            let text = "hello bonjour teh"
            let found = Spelling.misspelled(in: text, languages: ["en", "fr"]) { text, language in
                wrong[language]!.map { (text as NSString).range(of: $0) }
            }
            Check.equal(found.map { (text as NSString).substring(with: $0) }, ["teh"])
            Check.equal(Spelling.misspelled(in: text, languages: []) { _, _ in [NSRange(location: 0, length: 5)] }, [])
        }
        Check.test("a long line is cut between words, with or without spaces (262)") {
            for lead in 980...1_005 {
                let text = String(repeating: "字", count: lead) + "understanding" + String(repeating: "字", count: 1_200)
                let pieces = Spelling.pieces(text)
                Check.equal(pieces.map(\.text).joined(), text)
                Check.equal(pieces.filter { $0.text.contains("understanding") }.count, 1)
            }
            let emoji = String(repeating: "👩‍👩‍👧", count: 400)
            Check.equal(Spelling.pieces(emoji).map(\.text).joined(), emoji)
            Check.equal(Spelling.pieces(emoji).allSatisfy { !$0.text.contains("\u{FFFD}") }, true)
            let token = String(repeating: "x", count: 2_500)
            Check.equal(Spelling.pieces(token).map(\.from), [0, 1_000, 2_000])
            Check.equal(Spelling.pieces("one two three", size: 5).map(\.text), ["one ", "two ", "three"])
        }
    }
}
