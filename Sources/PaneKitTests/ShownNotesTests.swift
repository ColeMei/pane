import Foundation
import PaneKit

func runShownNotesTests() {
    Check.suite("Shown notes") {
        func shown(_ names: String...) -> ShownNotes {
            var notes = ShownNotes()
            names.forEach { notes.show($0) }
            return notes
        }

        Check.test("the note before is the last other one shown") {
            Check.equal(shown("a", "b").before("b"), "a")
            Check.equal(shown("a", "b", "a").before("a"), "b", "and back again")
            Check.equal(shown("a", "b", "b").before("b"), "a", "the same note twice is one visit")
            Check.equal(shown("a").before("a"), nil, "after a fresh launch there is none")
        }

        Check.test("a draft has no name, so the note before is the one it was opened from") {
            Check.equal(shown("a", "b").before(nil), "b")
        }

        Check.test("a renamed note keeps its place and a deleted one loses it") {
            var notes = shown("a", "b", "c")
            notes.rename("b", to: "b2")
            Check.equal(notes.before("c"), "b2")
            notes.forget("b2")
            Check.equal(notes.before("c"), "a")
        }

        Check.test("another folder starts again, and the list stays short") {
            var notes = shown("a", "b")
            notes.clear()
            Check.equal(notes.before(nil), nil)
            (0..<500).forEach { notes.show("n\($0)") }
            Check.expect(notes.names.count <= 50, "\(notes.names.count) kept")
        }
    }
}
