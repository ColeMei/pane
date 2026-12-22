import Foundation
import PaneKit

func runPresetThemesTests() {
    Check.suite("PresetThemes") {
        Check.test("only an untouched preset is brought up to date (251)") {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("pane-themes-\(UUID().uuidString)")
            let folder = root.appendingPathComponent("Themes"), bundled = root.appendingPathComponent("Bundled")
            for dir in [folder, bundled] { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
            defer { try? FileManager.default.removeItem(at: root) }

            func shipped(_ name: String) -> Data? {
                let git = Process(), pipe = Pipe()
                git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
                git.arguments = ["show", "db100b0:Themes/\(name)"]
                git.standardOutput = pipe
                git.standardError = FileHandle.nullDevice
                guard (try? git.run()) != nil else { return nil }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                git.waitUntilExit()
                return git.terminationStatus == 0 ? data : nil
            }
            // A shallow clone (CI) has no history to read the old presets from.
            guard let compact = shipped("Compact.css"), let reading = shipped("Reading.css") else { return }
            let edited = reading + Data("/* mine */".utf8)
            try? compact.write(to: folder.appendingPathComponent("Compact.css"))
            try? edited.write(to: folder.appendingPathComponent("Reading.css"))
            for name in ["Compact.css", "Reading.css"] {
                try? Data("new".utf8).write(to: bundled.appendingPathComponent(name))
            }

            Check.equal(PresetThemes.refresh(in: folder, from: bundled), ["Compact.css"])
            Check.equal(try? Data(contentsOf: folder.appendingPathComponent("Compact.css")), Data("new".utf8))
            Check.equal(try? Data(contentsOf: folder.appendingPathComponent("Reading.css")), edited, "an edited copy is untouched")
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("Compact.css"))
            Check.equal(PresetThemes.refresh(in: folder, from: bundled), [], "a deleted one stays deleted")
        }

        Check.test("a preset's headings follow the text size (259)") {
            for name in ["Compact.css", "Reading.css"] {
                let css = (try? String(contentsOfFile: "Themes/\(name)", encoding: .utf8)) ?? ""
                Check.equal(css.contains(".cm-editor"), true, "\(name) was read")
                let fixed = css.split(separator: "\n").filter {
                    $0.range(of: #"font-size:\s*[\d.]+px"#, options: .regularExpression) != nil
                }
                Check.equal(fixed, [])
            }
        }
    }
}
