import Foundation
import PaneKit

/// The welcome note is the only documentation most people will read, and it is the one string in the
/// product that is also a *specimen* — it has to be markdown worth rendering, not prose about
/// markdown. These cases guard the two ways it has gone wrong: naming something that stops being
/// true, and losing a construct it exists to demonstrate.
func runWelcomeNoteTests() {
    Check.suite("Welcome note") {
        let text = WelcomeNote.text()

        Check.test("teaches every key a new user needs, ⌘K included") {
            // ⌘K was absent from the first version for ten releases while carrying fifteen actions.
            for key in ["⌃⌥Space", "⌘N", "⌘P", "⌘K", "⇧⌘/"] {
                Check.expect(text.contains(key), "the note never mentions \(key)")
            }
        }

        Check.test("names no vault path") {
            // `~/Documents/Pane` is true only until someone moves their vault, after which the note
            // is a lie sitting in the user's own folder — and it is never rewritten, because it is an
            // ordinary note they own. Decision 129.
            for path in ["~/Documents", "Documents/Pane", "/Users/"] {
                Check.expect(!text.contains(path), "the note hardcodes \(path)")
            }
        }

        Check.test("is three things to try, none of them ticked (260)") {
            let boxes = text.split(separator: "\n").filter { $0.hasPrefix("- [") }
            Check.equal(boxes.count, 3)
            Check.expect(boxes.allSatisfy { $0.hasPrefix("- [ ] ") }, "Pane never ticks one for you")
        }

        Check.test("ends on an empty line to write on, with the caret there (260)") {
            Check.expect(text.hasSuffix("## Now write something\n"), "something follows the last heading")
            Check.equal(WelcomeNote.caret(in: text), text.utf16.count)
        }

        Check.test("prints the keys in force, not the ones it shipped with (68, 260)") {
            let mine = WelcomeNote.text(summon: "⌘J", grow: "⌃G", delete: "⌃D")
            for key in ["**⌘J** hides", "**⌃G** lets", "**⌃D** deletes"] { Check.expect(mine.contains(key), "no \(key)") }
            Check.expect(!mine.contains("⌃⌥Space") && !mine.contains("⌃X"))
            Check.equal(Settings.symbols(for: "Shift-Mod-/"), "⇧⌘/")
            Check.equal(Settings.symbols(for: "Ctrl-x"), "⌃X")
        }

        Check.test("a first launch writes it and says which file it is (260)") {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pane-welcome-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            let name = try? VaultLifecycle.create(vault: folder)
            let saved = name.flatMap { try? String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8) }
            Check.equal(saved, text)
            Check.equal(name.flatMap { WelcomeNote.filename(in: ["2026-01-01-0900-other.md", $0]) }, name)
        }

        Check.test("is found again by its name, a second copy too (260)") {
            Check.equal(WelcomeNote.filename(in: ["2026-01-01-0900-welcome-to-pane-1.md"]), "2026-01-01-0900-welcome-to-pane-1.md")
            Check.expect(WelcomeNote.filename(in: ["2026-01-01-0900-not-welcome-to-pane-notes.md"]) == nil)
        }

        Check.test("every list uses one marker") {
            // Decision 59: a new bullet takes the marker the list above is using. A note that mixes
            // `*` and `-` is teaching the opposite of what the editor does.
            let starred = text.split(separator: "\n").filter { $0.hasPrefix("* ") }
            Check.expect(starred.isEmpty, "mixes `*` bullets with `-`: \(starred)")
        }

        Check.test("its title is the one the filename will be slugged from") {
            Check.equal(MarkdownDocument.title(of: text), "Welcome to Pane")
        }

        Check.test("ends with exactly one trailing newline") {
            // Decision 10's promise applies to the note Pane writes itself, first of all.
            Check.expect(text.hasSuffix("\n"), "no trailing newline")
            Check.expect(!text.hasSuffix("\n\n"), "more than one trailing newline")
        }

        Check.test("stays short enough to finish") {
            // The brief's own constraint. All of it has to fit the first pane, or opening at the last line hides the title.
            let words = text.split(whereSeparator: { $0.isWhitespace }).count
            Check.expect(words < 100, "the welcome note has grown to \(words) words")
        }
    }
}
