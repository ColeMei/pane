import AppKit
import WebKit

// The JS geometry suite calls paneHost directly. Exercise Swift's actual queue and WebKit
// transport too, including the payload size that used to accumulate in Pane (228).
@main @MainActor
struct SwitcherBridge {
    static func require(_ ok: Bool, _ label: String) {
        if !ok {
            FileHandle.standardError.write(Data("FAIL (228) \(label)\n".utf8))
            exit(1)
        }
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { require(false, "bridge timed out") }
        Task {
            do {
                try await run()
                print("✓ (228) large pages, queue order, vault reset and failed delivery")
                exit(0)
            } catch {
                require(false, String(describing: error))
            }
        }
        app.run()
    }

    static func run() async throws {
        let editor = EditorWebView(frame: NSRect(x: 0, y: 0, width: 460, height: 440))
        let web = editor.webView
        try await web.evaluateJavaScript("""
            window.events = [];
            window.paneHost = {
                loadNote(title) { events.push(title) },
                showNotes(rows, total, query, gen, matches, more, indexed) {
                    window.page = [rows.length, rows.at(-1)?.title, total, query, gen, matches, more, indexed];
                    events.push(gen);
                },
                appendNotes(rows, gen, more) { events.push([rows.length, gen, more]) },
                showDeleted(rows) { events.push(rows[0].title) }
            };
            true
            """)
        let title = "汉字 📝 \"\u{0} \\ \n </script> " + String(repeating: "x", count: 540)
        let rows = EditorWebView.encode(Array(repeating: ["title": title], count: 100))
        var acknowledgements = 0
        editor.call("loadNote", ["old"])
        editor.callJSON("showNotes", [rows, "200", "\"中文\"", "1", "120", "true", "200"]) {
            acknowledgements += 1
        }
        editor.callJSON("appendNotes", [rows, "1", "false"])
        editor.call("loadNote", ["new"])
        editor.callJSON("showDeleted", [EditorWebView.encode([["title": "已删除"]])])
        let queued = try await web.evaluateJavaScript("events.length")
        require(queued as? Int == 0, "dispatched before ready")
        editor.markReady()
        let ok = try await web.callAsyncJavaScript("""
            return JSON.stringify(events) === JSON.stringify(["old", 1, [100, 1, false], "new", "已删除"])
                && JSON.stringify(page) === JSON.stringify([100, title, 200, "中文", 1, 120, true, 200])
            """, arguments: ["title": title], contentWorld: .page)
        require(ok as? Bool == true && acknowledgements == 1, "mixed queue or decoded arguments")

        for generation in 2...91 {
            await withCheckedContinuation { done in
                editor.callJSON("showNotes", [rows, "100", "\"\"", String(generation)]) {
                    done.resume()
                }
            }
        }
        let last = try await web.evaluateJavaScript("page[3] === '' && page[4] === 91")
        require(last as? Bool == true, "last generation")
        if CommandLine.arguments.contains("--measure") {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/vmmap")
            process.arguments = ["--summary", String(getpid())]
            try process.run()
            process.waitUntilExit()
            require(process.terminationStatus == 0, "vmmap")
        }
        // Clearing an open switcher on vault change must precede any new row actions (222).
        editor.callJSON("showNotes", ["[]", "0", "\"\"", "92", "0", "false", "0"])
        let cleared = try await web.evaluateJavaScript("page[0] === 0 && page[4] === 92")
        require(cleared as? Bool == true, "clear on vault switch")
        _ = try await web.evaluateJavaScript("delete window.paneHost")
        editor.callJSON("showDeleted", ["[]"]) { acknowledgements += 1 }
        let flushed = await withCheckedContinuation { done in
            editor.flushPendingMessages(timeout: 5) { done.resume(returning: $0) }
        }
        require(flushed && acknowledgements == 1, "acknowledged rows without a host")
    }
}
