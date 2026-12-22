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
    }
}
