import AppKit
import WebKit
import PaneKit

// Exercise the production controller, save timer and editor without a global hotkey (233).
@main @MainActor
struct EditorRecovery {
    static func require(_ ok: Bool, _ label: String) {
        if !ok {
            FileHandle.standardError.write(Data("FAIL (233) \(label)\n".utf8))
            exit(1)
        }
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        DispatchQueue.main.asyncAfter(deadline: .now() + 35) { require(false, "timeout") }
        Task {
            do {
                try await run()
                print("✓ (233) WebContent recovery, caret and pending save")
                exit(0)
            } catch {
                require(false, String(describing: error))
            }
        }
        app.run()
    }

    static func waitFor(_ label: String, _ check: () async throws -> Bool) async throws {
        for _ in 0..<300 {
            if try await check() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        require(false, label)
    }

    static func run() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: false)
        require(root.lastPathComponent.hasPrefix("pane-recovery-") &&
                support.resolvingSymlinksInPath().path.hasPrefix(root.path + "/"), "isolated HOME")
        let folder = root.appendingPathComponent("vault")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let name = "2026-12-15-1200-recovery.md"
        let file = folder.appendingPathComponent(name)
        let original = "one two\n"
        let changed = "one 中文📝two\n"
        let caret = "one 中文📝".utf16.count
        try Data(original.utf8).write(to: file)
        // (236) Exercise the real showNotes acknowledgement and second page.
        let initialCount = 196
        for index in 1..<initialCount {
            try Data("fixture \(index)\n".utf8).write(to: folder.appendingPathComponent("fixture-\(index).md"))
        }
        let vault = VaultService(vault: folder, deletedStore: root.appendingPathComponent("deleted"), useDiskIndex: false)
        defer { vault.shutdown() }
        let state = StateStore()
        state.update {
            $0.recordOpen(name, at: Date())
            _ = $0.togglePin(name)
        }
        let pane = PaneController(vault: vault, state: state, settings: SettingsStore())
        let old = pane.editor.webView
        let view = "document.querySelector('.cm-content')?.cmTile?.root.view"
        try await waitFor("initial note") {
            try await old.evaluateJavaScript("\(view)?.state.doc.toString() === 'one two\\n'") as? Bool == true
        }
        // The next page will start its own query sequence back at one.
        pane.editor(pane.editor, didReceive: .requestNotes(query: "", generation: 42, refresh: true))
        _ = try await old.evaluateJavaScript("""
            \(view).dispatch({changes:{from:4,insert:"中文📝"}, selection:{anchor:\(caret)}}); true
            """)
        try await waitFor("Swift received edit") { state.value.note(name).caretOffset == caret }
        require(try Data(contentsOf: file) == Data(original.utf8), "edit still pending")
        var acknowledged = false
        pane.editor.call("setPinned", [false]) { acknowledged = true }
        old.navigationDelegate?.webViewWebContentProcessDidTerminate?(old)
        try await waitFor("debounced save") { try Data(contentsOf: file) == Data(changed.utf8) }
        print("✓ (233) pending edit saved to disk")
        try await waitFor("replacement web view") { pane.editor.webView !== old }
        let fresh = pane.editor.webView
        try await waitFor("text and UTF-16 caret") {
            try await fresh.evaluateJavaScript("""
                \(view)?.state.doc.toString() === 'one 中文📝two\\n' &&
                \(view).state.selection.main.head === \(caret)
                """) as? Bool == true
        }
        require(!acknowledged, "discarded retired page acknowledgement")
        let pinned = try await fresh.evaluateJavaScript("document.getElementById('pin').getAttribute('aria-pressed')")
        require(pinned as? String == "true", "restored pin")
        require(!pane.isVisible, "hidden pane stayed hidden")

        // Keep the detached page alive to exercise late messages and duplicate termination.
        _ = try await old.evaluateJavaScript("""
            window.webkit.messageHandlers.pane.postMessage({type:'edited', text:'stale', caret:0}); true
            """)
        pane.editor.webViewWebContentProcessDidTerminate(old)
        require(pane.editor.webView === fresh, "ignored duplicate termination")
        pane.flush(trigger: .lostFocus)
        require(vault.drain(timeout: 2), "drain after late message")
        require(try Data(contentsOf: file) == Data(changed.utf8), "ignored stale edit")
        _ = try await fresh.evaluateJavaScript("window.paneHost.openSwitcher(); true")
        try await waitFor("new page can search from generation one") {
            try await fresh.evaluateJavaScript("!!document.querySelector('.switcher__row')") as? Bool == true
        }
        try await waitFor("second page before scrolling") {
            try await fresh.evaluateJavaScript("document.querySelectorAll('.switcher__row').length === \(initialCount)") as? Bool == true
        }
        print("✓ (236) both pages delivered before scrolling")
        print("✓ (233) stale messages and fresh search generations")

        // Restart again before a draft has a filename, with the switcher still open.
        pane.createNote(title: "")
        _ = try await fresh.evaluateJavaScript("""
            \(view).dispatch({changes:{from:0,insert:'draft'}, selection:{anchor:2}}); true
            """)
        let delivered = await withCheckedContinuation { done in
            pane.editor.flushPendingMessages { done.resume(returning: $0) }
        }
        require(delivered && pane.currentFilename == nil, "draft still pending")
        fresh.navigationDelegate?.webViewWebContentProcessDidTerminate?(fresh)
        try await waitFor("draft saved and adopted") { pane.currentFilename != nil }
        try await waitFor("draft recovered with caret") {
            try await pane.editor.webView.evaluateJavaScript("""
                \(view)?.state.doc.toString() === 'draft' && \(view).state.selection.main.head === 2
                """) as? Bool == true
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".md") }
        require(names.count == initialCount + 1, "exactly one new note")
        let draft = folder.appendingPathComponent(pane.currentFilename!)
        require(try Data(contentsOf: draft) == Data("draft\n".utf8), "new note bytes")
        _ = try await pane.editor.webView.evaluateJavaScript("""
            \(view).dispatch({changes:{from:5,insert:'!'}}); true
            """)
        try await waitFor("continued editing after recovery") {
            try Data(contentsOf: draft) == Data("draft!\n".utf8)
        }
        print("✓ (233) draft adopted once and editable after recovery")

        // (240) WebKit's own Reload empties the page. The next letter must not be saved as the note.
        let page = pane.editor.webView
        _ = page.reload()
        try await Task.sleep(for: .milliseconds(700))
        _ = try await page.evaluateJavaScript("""
            \(view).dispatch({changes:{from:\(view).state.doc.length,insert:'?'}}); true
            """)
        try await waitFor("an edit after a reload keeps the note") {
            let saved = try Data(contentsOf: draft)
            require(saved != Data("?\n".utf8), "(240) a reload cost the note")
            return saved == Data("draft!?\n".utf8)
        }
        // And if a page ever does start over, it is handed the note back.
        pane.editor.call("loadNote", ["", "", 0, false])
        _ = try await page.evaluateJavaScript("window.webkit.messageHandlers.pane.postMessage({type:'ready'}); true")
        try await waitFor("(240) a page that starts over gets the note back") {
            try await page.evaluateJavaScript("\(view)?.state.doc.toString() === 'draft!?'") as? Bool == true
        }
        print("✓ (240) a reload never costs a note")

        // (261) A key the page handles after Swift has moved to the next note belongs to neither file.
        let next = folder.appendingPathComponent("fixture-7.md")
        let left = try Data(contentsOf: folder.appendingPathComponent(pane.currentFilename!))
        let leftName = pane.currentFilename!
        _ = try await pane.editor.webView.evaluateJavaScript("""
            (() => { const load = window.paneHost.loadNote;
              window.paneHost.loadNote = (...a) => { window.paneHost.loadNote = load;
                \(view).dispatch({changes:{from:0,insert:'late '}}); load(...a); }; })(); true
            """)
        pane.open("fixture-7.md")
        try await waitFor("the next note is on screen") {
            try await pane.editor.webView.evaluateJavaScript("""
                \(view).state.doc.toString() === 'fixture 7\\n'
                """) as? Bool == true
        }
        try await Task.sleep(for: .milliseconds(800))
        pane.flush(trigger: .lostFocus)
        require(vault.drain(timeout: 2), "drain after a late key")
        require(try Data(contentsOf: next) == Data("fixture 7\n".utf8), "a late key never lands in the next note")
        require(try Data(contentsOf: folder.appendingPathComponent(leftName)) == left, "the note left is whole")
        _ = try await pane.editor.webView.evaluateJavaScript("""
            \(view).dispatch({changes:{from:9,insert:'!'}}); true
            """)
        try await waitFor("the next note still saves") { try Data(contentsOf: next) == Data("fixture 7!\n".utf8) }
        print("✓ (261) a late key never lands in the next note")

        // (242) Hiding ends whatever is open over the note, and never keeps the height it needed.
        let shown = pane.editor.webView
        func overlay(_ attribute: String) async throws -> Bool {
            try await shown.evaluateJavaScript("document.querySelector('[\(attribute)]') !== null") as? Bool == true
        }
        pane.summon()
        if pane.isAutoSizing { pane.toggleAutoSizing() }
        let resting = pane.panel.frame.height
        for (open, attribute) in [("openSwitcher", "data-switcher"), ("openActions", "data-actions"), ("find", "data-find")] {
            _ = try await shown.evaluateJavaScript(open == "find"
                ? "document.querySelector('.cm-content').dispatchEvent(new KeyboardEvent('keydown', {key:'f', code:'KeyF', metaKey:true, bubbles:true, cancelable:true})); true"
                : "window.paneHost.\(open)(); true")
            try await waitFor("(242) \(attribute) opened") { try await overlay(attribute) }
            if attribute != "data-find" {
                try await waitFor("(242) \(attribute) grew the pane") { pane.panel.frame.height > resting + 1 }
            }
            pane.dismiss()
            try await waitFor("(242) hiding closes \(attribute)") { try await !overlay(attribute) }
            pane.summon()
            require(abs(pane.panel.frame.height - resting) < 1,
                    "(242) back at its own height after \(attribute): \(pane.panel.frame.height), was \(resting)")
        }
        pane.dismiss()
        pane.toggleAutoSizing()
        print("✓ (242) hiding closes ⌘P, ⌘K and Find")

        // (244) Undo on the delete message puts the note back as it was, pin and last letters included.
        pane.open(name)
        try await waitFor("(244) the pinned note is open") {
            try await shown.evaluateJavaScript("\(view).state.doc.toString() === 'one 中文📝two\\n'") as? Bool == true
        }
        _ = try await shown.evaluateJavaScript("""
            \(view).dispatch({changes:{from:0,insert:"last "}}); true
            """)
        _ = await withCheckedContinuation { done in pane.editor.flushPendingMessages { done.resume(returning: $0) } }
        pane.editor(pane.editor, didReceive: .deleteNote(filename: name, generation: nil))
        try await waitFor("(244) deleted") { !FileManager.default.fileExists(atPath: file.path) && pane.currentFilename != name }
        try await waitFor("(244) the message offers Undo") {
            try await shown.evaluateJavaScript("document.querySelector('#toast button')?.textContent === 'Undo'") as? Bool == true
        }
        _ = try await shown.evaluateJavaScript("""
            document.querySelector('#toast button').dispatchEvent(new MouseEvent('mousedown', {bubbles:true, cancelable:true})); true
            """)
        try await waitFor("(244) the note is back and open") {
            pane.currentFilename == name && (try? Data(contentsOf: file)) == Data("last \(changed)".utf8)
        }
        require(state.value.note(name).isPinned, "(244) still pinned")
        print("✓ (244) Undo on the delete message")

        // (234) A parked pane must never change delivery for other windows.
        let originalCoalescing = NSEvent.isMouseCoalescingEnabled
        defer { NSEvent.isMouseCoalescingEnabled = originalCoalescing }
        for initial in [true, false] {
            NSEvent.isMouseCoalescingEnabled = initial
            pane.editor(pane.editor, didReceive: .actionsOpen(open: true, height: 0))
            require(NSEvent.isMouseCoalescingEnabled == initial, "parked overlay")
            pane.summon()
            require(!NSEvent.isMouseCoalescingEnabled, "visible actions receive motion")
            pane.editor(pane.editor, didReceive: .switcherOpen(open: true, height: 0))
            pane.editor(pane.editor, didReceive: .actionsOpen(open: false, height: 0))
            require(!NSEvent.isMouseCoalescingEnabled, "switcher retains motion")
            pane.editor(pane.editor, didReceive: .switcherOpen(open: false, height: 0))
            require(NSEvent.isMouseCoalescingEnabled == initial, "last overlay closed")
            pane.editor(pane.editor, didReceive: .switcherOpen(open: true, height: 0))
            pane.dismiss()
            require(NSEvent.isMouseCoalescingEnabled == initial, "dismiss restores delivery")
            pane.editor(pane.editor, didReceive: .switcherOpen(open: false, height: 0))
        }
        print("✓ (234) overlay mouse delivery and restoration")
    }
}
