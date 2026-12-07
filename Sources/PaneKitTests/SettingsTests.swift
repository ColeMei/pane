import Foundation
import PaneKit

func runSettingsTests() {
    Check.suite("Menu key equivalents") {

        func check(_ binding: String, _ key: String, _ modifiers: Set<Settings.Modifier>) {
            let combo = Settings.menuKeyEquivalent(for: binding)
            Check.equal(combo?.key, key)
            Check.equal(combo?.modifiers, modifiers)
        }

        // The File menu reads these from the same table the Shortcuts tab records into, so a
        // rebound New Note moves the menu's key with it. They used to be literals in AppDelegate,
        // which made ⌘N and ⌘P the two rebindable actions that could not be rebound.
        Check.test("plain command") { check("Mod-n", "n", [.command]) }
        Check.test("shift and command") { check("Shift-Mod-p", "p", [.command, .shift]) }
        Check.test("control alone") { check("Ctrl-x", "x", [.control]) }
        Check.test("option and command") { check("Alt-Mod-,", ",", [.option, .command]) }
        Check.test("punctuation key") { check("Shift-Mod-/", "/", [.command, .shift]) }
        Check.test("bracket key") { check("Mod-[", "[", [.command]) }

        // Anything it cannot express returns nil, and the item drops its key rather than
        // advertising one that is not what the editor is bound to.
        Check.test("named keys are declined") {
            Check.equal(Settings.menuKeyEquivalent(for: "Mod-Enter") == nil, true)
        }
        Check.test("an empty binding is declined") {
            Check.equal(Settings.menuKeyEquivalent(for: "") == nil, true)
        }
        Check.test("an unknown modifier is declined") {
            Check.equal(Settings.menuKeyEquivalent(for: "Hyper-n") == nil, true)
        }

        // Every shipped default has to survive the round trip, or a menu item silently loses its key.
        // `allShortcuts`, not `shortcutActions`: the File menu carries New Note and Browse Notes,
        // and both are fixed rather than recordable — which table a key lives in has nothing to do
        // with whether a menu item can express it.
        Check.test("every shipped binding is expressible") {
            for action in Settings.allShortcuts {
                Check.equal(
                    Settings.menuKeyEquivalent(for: action.standard) != nil,
                    true,
                    "\(action.key) → \(action.standard)"
                )
            }
        }

        // The two tables must not overlap, and between them must bind every action the app runs.
        // A key in both would take a recorder row *and* be documented as fixed; a key in neither
        // would be an action with no shipped binding, which decision 31 calls a worse lie than an
        // absent row.
        Check.test("no action is in both tables") {
            let recordable = Set(Settings.shortcutActions.map(\.key))
            let fixed = Set(Settings.fixedShortcuts.map(\.key))
            Check.equal(recordable.intersection(fixed).isEmpty, true)
        }
        Check.test("every action resolves to a binding") {
            for action in Settings.allShortcuts {
                Check.equal(Settings.standardShortcuts[action.key]?.isEmpty == false, true, action.key)
            }
        }
    }

    Check.suite("Footer count setting") {

        func decode(_ json: String) -> Settings? {
            try? JSONDecoder().decode(Settings.self, from: Data(json.utf8))
        }

        Check.test("round-trips through the file") {
            for count in Settings.FooterCount.allCases {
                var settings = Settings()
                settings.footerCount = count
                let data = try! JSONEncoder().encode(settings)
                Check.equal(try! JSONDecoder().decode(Settings.self, from: data).footerCount, count)
            }
        }

        Check.test("an unknown value costs that field, not the file") {
            let s = decode(#"{"footerCount": "syllables", "textSize": 21}"#)
            Check.equal(s?.footerCount, .words)
            Check.equal(s?.textSize, 21)
        }

        Check.test("a file written before this setting existed counts words") {
            Check.equal(decode(#"{"textSize": 15}"#)?.footerCount, .words)
        }

        Check.test("the other one is the other one, both ways") {
            Check.equal(Settings.FooterCount.words.other, .characters)
            Check.equal(Settings.FooterCount.characters.other, .words)
        }
    }

    Check.suite("Switcher order setting") {

        func decode(_ json: String) -> Settings? {
            try? JSONDecoder().decode(Settings.self, from: Data(json.utf8))
        }

        Check.test("round-trips through the file") {
            for order in Settings.NoteOrder.allCases {
                var settings = Settings()
                settings.noteOrder = order
                let data = try! JSONEncoder().encode(settings)
                Check.equal(try! JSONDecoder().decode(Settings.self, from: data).noteOrder, order)
            }
        }

        Check.test("an unknown order costs that field, not the file") {
            // Decoded as a string and mapped for exactly this: `decodeIfPresent(NoteOrder.self,…)`
            // throws, and a throw here takes every other setting in the file down with it.
            let s = decode(#"{"noteOrder": "byVibes", "textSize": 21}"#)
            Check.equal(s?.noteOrder, .modified)
            Check.equal(s?.textSize, 21)
        }

        Check.test("a file written before this setting existed reads as the default") {
            Check.equal(decode(#"{"textSize": 15}"#)?.noteOrder, .modified)
        }

        Check.test("every mode has a label, and they are distinct") {
            let labels = Settings.NoteOrder.allCases.map(\.label)
            Check.equal(labels.allSatisfy { !$0.isEmpty }, true)
            Check.equal(Set(labels).count, labels.count)
        }
    }

    Check.suite("Disk index setting (D1)") {
        Check.test("defaults to true and round-trips false") {
            let missing = try? JSONDecoder().decode(Settings.self, from: Data(#"{"textSize": 15}"#.utf8))
            Check.equal(missing?.useDiskIndex, true)

            var disabled = Settings()
            disabled.useDiskIndex = false
            let data = try! JSONEncoder().encode(disabled)
            Check.equal(try! JSONDecoder().decode(Settings.self, from: data).useDiskIndex, false)
        }
    }
}
