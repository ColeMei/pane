import Foundation
import PaneKit

func runNotesPlaceTests() {
    Check.suite("Keep notes on") {
        let own = URL(fileURLWithPath: "/Users/me/Notes/Mine")
        let cloud = URL(fileURLWithPath: "/Users/me/Library/Mobile Documents/com~apple~CloudDocs/Pane")
        let cloudOwn = cloud.deletingLastPathComponent().appendingPathComponent("Work/Notes")

        Check.test("the side the notes are already on never offers to move them (258)") {
            Check.expect(NotesPlace.move(from: own, pressing: .thisMac) == nil, "a folder of one's own is this Mac")
            Check.expect(NotesPlace.move(from: cloud, pressing: .iCloudDrive) == nil)
            Check.expect(NotesPlace.move(from: cloudOwn, pressing: .iCloudDrive) == nil, "any folder in iCloud Drive")
        }

        Check.test("the other side does (258)") {
            Check.expect(NotesPlace.move(from: own, pressing: .iCloudDrive) == .iCloudDrive)
            Check.expect(NotesPlace.move(from: cloud, pressing: .thisMac) == .thisMac)
        }
    }

    Check.suite("Settings file") {
        Check.test("an edit in Settings keeps every other key (258)") {
            let json = #"""
            {"summonHotkey":"ctrl+opt+shift+b","dismissMode":"escapeOnly","recentlyDeletedDays":90,"showDockIcon":true,
             "showMenuBarIcon":false,"launchAtLogin":true,"checkForUpdates":false,"checkSpelling":false,"appearance":"dark",
             "accent":"#5258c9","markdownTheme":"Reading.css","textSize":19,"translucentPanes":false,"vaultPath":"/tmp/somewhere"}
            """#
            guard var settings = try? JSONDecoder().decode(Settings.self, from: Data(json.utf8)),
                let before = try? JSONEncoder().encode(settings),
                var want = try? JSONSerialization.jsonObject(with: before) as? [String: Any]
            else { return Check.expect(false, "does not load") }
            Check.equal(want["accent"] as? String, "#5258c9")
            Check.equal(want["checkSpelling"] as? Bool, false)
            settings.textSize = 21
            want["textSize"] = 21
            let after = (try? JSONEncoder().encode(settings)).flatMap { try? JSONSerialization.jsonObject(with: $0) }
            Check.expect(NSDictionary(dictionary: want).isEqual(after), "only the size changed")
        }
    }
}
