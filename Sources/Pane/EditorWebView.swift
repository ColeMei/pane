import AppKit
import Foundation
import PaneKit
import WebKit

/// Everything the web layer can tell Swift.
///
/// Mirrors `OutboundMessage` in `Editor/src/main.ts` exactly. Decoded into a Swift enum at the
/// boundary rather than passed around as a dictionary, so a message the web layer stops sending
/// becomes a compile error here instead of a silent no-op at runtime.
enum PaneMessage {
    case ready
    case edited(text: String, caret: Int)
    case caret(caret: Int, scrollLine: Int)
    case requestNotes(query: String, generation: Int, refresh: Bool)
    case requestMoreNotes(generation: Int, offset: Int)
    case openNote(filename: String, generation: Int?)
    case createNote(title: String, generation: Int?)
    case togglePin(filename: String?, generation: Int?)
    case deleteNote(filename: String, generation: Int?)
    case close
    case contentHeight(CGFloat)
    /// ⌘P opened or closed. Carries the height the list wants — measured once per opening, not
    /// per keystroke; see `reportHeight` in switcher.ts. It used to carry only the flag, and Swift
    /// made the height up from a constant.
    case switcherOpen(open: Bool, height: CGFloat)
    /// ⌘K opened or closed. Carries the panel's measured height, because how tall it is depends on
    /// how many rows survived the filter — and the pane has to grow to hold it.
    case actionsOpen(open: Bool, height: CGFloat)
    case revealInFinder
    /// ⌘-click on a link (decision 138). Carries the link node's **raw text**, deliberately not a
    /// URL: the page decides what is a link, `LinkTarget` decides what may be opened, and keeping
    /// those apart is what puts the half that can be wrong quietly somewhere it can be tested.
    case openLink(target: String)
    /// The text on screen after a pause, with code and links blanked. Offsets are UTF-16 (255).
    case spellCheck(generation: Int, chunks: [(from: Int, text: String)])
    /// The misspelled word under a right-click, or empty (256).
    case contextWord(String)
    /// ⌘K row fifteen (decision 103): rename the file behind this note by hand.
    case renameFile
    case openSettings
    /// The buffer travels with both of these rather than Swift using its own copy, which the write
    /// debounce (decision 10) leaves up to 500 ms behind what is on screen.
    case copyAsMarkdown(text: String)
    case exportNote(text: String)
    /// `NSWindow.sharingType` is a window property, so the web layer can only ask (decision 36).
    case toggleHideFromCapture
    /// ⇧⌘/. Auto-sizing is window state, so only Swift can hold it (decision 40).
    case toggleAutoSizing
    case toggleSpaceBehaviour
    case toggleFooterCount
    /// ⌘D. Carries the buffer rather than re-reading the file, so a duplicate taken mid-sentence
    /// contains the sentence.
    case duplicateNote(text: String)
    case requestDeleted
    case undoDelete
    case restoreDeleted(storedName: String)
    /// Permanent removal from the holding folder, chosen per row. The one destructive action
    /// in Pane with no undo behind it, which is why it is asked for explicitly.
    case forgetDeleted(storedName: String)
    /// ⌘= / ⌘− / ⌘0. Swift owns `Settings.textSize`, so the web layer asks rather than sets.
    case textSize(action: String)
    /// ⌘[ / ⌘]. The visit history lives in `PaneController`, so this only asks.
    case navigate(back: Bool)
    /// Where the window may be dragged from, in CSS pixels with a top-left origin. Sent by the web
    /// layer because only it knows where its own buttons ended up.
    ///
    /// `close` is the close dot on its own, named rather than indexed out of `exclusions` — it is in
    /// that list too, but reading it back by document order would break the first time the pin
    /// enters the bar. Decision 107 needs it to light the dot from Swift, because a WKWebView in a
    /// window that is not key never sees the pointer.
    case dragRegions(titleBar: CGRect, exclusions: [CGRect], close: CGRect)
    /// The format bar's heading button was pressed. Carries the button's rect (CSS pixels, top-left
    /// origin) and the caret's current heading level, so the menu can tick it.
    case headingMenu(button: CGRect, level: Int?)
    /// Scratch-only bench probe: in-page ⌘P timing from input/open to DOM render and 2nd rAF (PLAN-0.8.0 §7).
    case benchSwitcherPaint(
        seq: Int, query: String, isOpen: Bool, renderMs: Double, raf1Ms: Double, paintMs: Double, rows: Int, total: Int
    )
    /// Scratch-only bench probe: in-page editor keystroke timing (keystroke -> rendered and 2nd rAF).
    case benchEditorKey(
        seq: Int, renderMs: Double, raf1Ms: Double, paintMs: Double, docLength: Int
    )

    init?(body: Any) {
        guard let dict = body as? [String: Any], let type = dict["type"] as? String else { return nil }

        func string(_ key: String) -> String { dict[key] as? String ?? "" }
        func number(_ key: String) -> Double { (dict[key] as? NSNumber)?.doubleValue ?? 0 }

        func optionalInt(_ key: String) -> Int? { (dict[key] as? NSNumber)?.intValue }

        switch type {
        case "ready":
            self = .ready
        case "edited":
            self = .edited(text: string("text"), caret: Int(number("caret")))
        case "caret":
            self = .caret(caret: Int(number("caret")), scrollLine: Int(number("scrollLine")))
        case "requestNotes":
            self = .requestNotes(
                query: string("query"),
                generation: Int(number("generation")),
                refresh: dict["refresh"] as? Bool ?? false
            )
        case "requestMoreNotes":
            self = .requestMoreNotes(
                generation: Int(number("generation")),
                offset: Int(number("offset"))
            )
        case "openNote":
            self = .openNote(filename: string("filename"), generation: optionalInt("generation"))
        case "createNote":
            self = .createNote(title: string("title"), generation: optionalInt("generation"))
        case "togglePin":
            self = .togglePin(filename: dict["filename"] as? String, generation: optionalInt("generation"))
        case "deleteNote":
            self = .deleteNote(filename: string("filename"), generation: optionalInt("generation"))
        case "close":
            self = .close
        case "contentHeight":
            self = .contentHeight(CGFloat(number("height")))
        case "switcherOpen":
            self = .switcherOpen(
                open: dict["open"] as? Bool ?? false,
                height: CGFloat(number("height"))
            )
        case "actionsOpen":
            self = .actionsOpen(
                open: dict["open"] as? Bool ?? false,
                height: CGFloat(number("height"))
            )
        case "revealInFinder":
            self = .revealInFinder
        case "openLink":
            self = .openLink(target: string("target"))
        case "spellCheck":
            let chunks = (dict["chunks"] as? [[String: Any]] ?? []).compactMap { chunk -> (from: Int, text: String)? in
                guard let from = chunk["from"] as? Int, let text = chunk["text"] as? String else { return nil }
                return (from, text)
            }
            self = .spellCheck(generation: dict["generation"] as? Int ?? 0, chunks: chunks)
        case "contextWord":
            self = .contextWord(string("word"))
        case "renameFile":
            self = .renameFile
        case "copyAsMarkdown":
            self = .copyAsMarkdown(text: string("text"))
        case "exportNote":
            self = .exportNote(text: string("text"))
        case "toggleHideFromCapture":
            self = .toggleHideFromCapture
        case "toggleAutoSizing":
            self = .toggleAutoSizing
        case "toggleSpaceBehaviour":
            self = .toggleSpaceBehaviour
        case "toggleFooterCount":
            self = .toggleFooterCount
        case "duplicateNote":
            self = .duplicateNote(text: string("text"))
        case "undoDelete":
            self = .undoDelete
        case "requestDeleted":
            self = .requestDeleted
        case "restoreDeleted":
            self = .restoreDeleted(storedName: string("storedName"))
        case "forgetDeleted":
            self = .forgetDeleted(storedName: string("storedName"))
        case "textSize":
            self = .textSize(action: string("action"))
        case "navigate":
            self = .navigate(back: dict["back"] as? Bool ?? true)
        case "openSettings":
            self = .openSettings
        case "dragRegions":
            self = .dragRegions(
                titleBar: Self.rect(dict["titleBar"]),
                exclusions: (dict["exclusions"] as? [Any] ?? []).map(Self.rect),
                close: Self.rect(dict["close"])
            )
        case "headingMenu":
            self = .headingMenu(
                button: Self.rect(dict["button"]),
                level: (dict["level"] as? NSNumber)?.intValue
            )
        case "benchSwitcherPaint":
            guard BuildProfile.current == .scratch else { return nil }
            self = .benchSwitcherPaint(
                seq: Int(number("seq")),
                query: string("query"),
                isOpen: dict["isOpen"] as? Bool ?? false,
                renderMs: number("renderMs"),
                raf1Ms: number("raf1Ms"),
                paintMs: number("paintMs"),
                rows: Int(number("rows")),
                total: Int(number("total"))
            )
        case "benchEditorKey":
            guard BuildProfile.current == .scratch else { return nil }
            self = .benchEditorKey(
                seq: Int(number("seq")),
                renderMs: number("renderMs"),
                raf1Ms: number("raf1Ms"),
                paintMs: number("paintMs"),
                docLength: Int(number("docLength"))
            )
        default:
            return nil
        }
    }

    private static func rect(_ any: Any?) -> CGRect {
        guard let r = any as? [String: Any] else { return .zero }
        return CGRect(
            x: (r["x"] as? NSNumber)?.doubleValue ?? 0,
            y: (r["y"] as? NSNumber)?.doubleValue ?? 0,
            width: (r["width"] as? NSNumber)?.doubleValue ?? 0,
            height: (r["height"] as? NSNumber)?.doubleValue ?? 0
        )
    }
}

@MainActor
protocol EditorWebViewDelegate: AnyObject {
    func editorProcessDidTerminate(_ editor: EditorWebView)
    func editor(_ editor: EditorWebView, didReceive message: PaneMessage)
}

/// The pane's web view, and the Swift half of decision 4's bridge.
///
/// One WKScriptMessageHandler inbound. Outbound row batches travel as data (228).
/// The editor is one self-contained HTML file.
@MainActor
final class EditorWebView: NSView, WKNavigationDelegate {

    weak var delegate: (any EditorWebViewDelegate)?

    private(set) var webView: WKWebView
    private let material = NSVisualEffectView()
    private let dragOverlay = DragOverlayView()

    /// The close dot, **top-left origin in CSS pixels**, exactly as the web layer measured it.
    ///
    /// Kept unflipped for the same reason `DragOverlayView` keeps its regions unflipped: the message
    /// is delivered asynchronously, so a pane that resized between the web layer measuring and Swift
    /// applying would flip against the wrong height. Flip at read time, against the bounds in force.
    private var closeButtonTopLeft: CGRect = .zero

    private enum Invocation {
        case script(String)
        case rows(method: String, payload: String)
    }

    private struct PendingCall {
        let invocation: Invocation
        let completion: (@MainActor () -> Void)?
    }

    /// Calls queued before the web layer said `ready`. The bundle loads in a few milliseconds, but
    /// "a few" is not "zero", and the first `loadNote` routinely wins that race on a warm launch.
    private var pendingCalls: [PendingCall] = []
    private var isReady = false
    /// The number of the last note load. An edit or caret that carries another one belongs to a
    /// note Swift has already left (261).
    private var loadNumber = 0

    override init(frame frameRect: NSRect) {
        webView = Self.makeWebView(frame: frameRect)
        super.init(frame: frameRect)

        // The real material, underneath everything.
        //
        // CSS `backdrop-filter` cannot do this job: inside a WKWebView it blurs the *page's* own
        // content, and the desktop behind a transparent window is not page content — so the pane was
        // a flat 88%-alpha rectangle with no blur at all. Only an NSVisualEffectView can sample what
        // is behind the window.
        //
        // `state = .active` is the line that matters. The default, `.followsWindowActiveState`,
        // desaturates the material whenever the owning app is not frontmost — and Pane's whole
        // premise is being usable while another app is frontmost, so the default would make the pane
        // change appearance exactly when it is doing its job.
        material.blendingMode = .behindWindow
        material.state = .active
        material.material = .popover
        material.wantsLayer = true
        material.layer?.cornerRadius = Self.cornerRadius
        material.layer?.masksToBounds = true
        addSubview(material)

        installWebView()
        // Above the web view, and transparent to every click except the ones in the title bar's
        // empty space.
        addSubview(dragOverlay)
    }

    private static func makeWebView(frame: CGRect) -> WKWebView {
        let configuration = WKWebViewConfiguration()

        // Nothing to persist: no cookies, no localStorage, no cache. All state lives in state.json
        // and the vault, and an ephemeral store keeps the footprint honest against the 150 MB bar.
        configuration.websiteDataStore = .nonPersistent()
        configuration.suppressesIncrementalRendering = false

        return ClickThroughWebView(frame: frame, configuration: configuration)
    }

    private func installWebView() {
        webView.navigationDelegate = self
        let bridge = MessageBridge()

        webView.configuration.userContentController.add(bridge, name: "pane")
        bridge.onMessage = { [weak self, weak webView] message, load in
            guard let self, self.webView === webView else { return }
            if let load, load != self.loadNumber { return }
            self.delegate?.editor(self, didReceive: message)
        }

        // The window is a transparent hole; the material is CSS. Without both of these the web view
        // paints an opaque white rectangle over the panel's rounded corners.
        webView.setValue(false, forKey: "drawsBackground")
        webView.underPageBackgroundColor = .clear

        webView.allowsMagnification = false
        webView.allowsBackForwardNavigationGestures = false

        #if DEBUG
        webView.isInspectable = true
        #endif

        addSubview(webView, positioned: .above, relativeTo: material)
    }

    // A new view gives messages and asynchronous acknowledgements a page identity (233).
    func webViewWebContentProcessDidTerminate(_ terminated: WKWebView) {
        guard terminated === webView else { return }
        isReady = false
        loadNumber = 0
        pendingCalls.removeAll()
        terminated.navigationDelegate = nil
        webView = Self.makeWebView(frame: bounds)
        terminated.removeFromSuperview()
        installWebView()
        delegate?.editorProcessDidTerminate(self)
        load()
    }

    /// Matches `--radius-panel` in `tokens.css`. The web layer still draws the hairline border and
    /// its own rounding; this only stops the material's square corners showing through them.
    static let cornerRadius: CGFloat = 14

    /// Whether Swift draws the material, or the web layer paints a flat background instead.
    var isTranslucent: Bool {
        get { !material.isHidden }
        set { material.isHidden = !newValue }
    }

    /// Both subviews fill the view exactly. Explicit rather than autoresizing masks: this view is
    /// installed as a window's `contentView` at zero size and resized once the window has a frame,
    /// and proportional autoresizing from a zero rect is a coin toss.
    override func layout() {
        super.layout()
        material.frame = bounds
        webView.frame = bounds
        dragOverlay.frame = bounds
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: - Loading

    /// Where the editor bundle lives: inside the app bundle when packaged, and — so that
    /// `swift run Pane` is a usable way to iterate — the repository's `Editor/dist` otherwise.
    static func bundleURL() -> URL? {
        if let resource = Bundle.main.resourceURL {
            let packaged = resource.appendingPathComponent("Editor/index.html")
            if FileManager.default.fileExists(atPath: packaged.path) { return packaged }
        }
        if let override = ProcessInfo.processInfo.environment["PANE_EDITOR_HTML"] {
            return URL(fileURLWithPath: override)
        }
        // Executable at .build/<config>/Pane, so the package root is three levels up.
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let root = executable.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let development = root.appendingPathComponent("Editor/dist/index.html")
        return FileManager.default.fileExists(atPath: development.path) ? development : nil
    }

    func load() {
        guard let url = Self.bundleURL() else {
            NSLog("Pane: editor bundle not found — run Scripts/build-app.sh")
            return
        }
        webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
    }

    /// The page is loaded once and never navigates. A reload, or a file dropped on the title bar,
    /// would replace the editor with an empty page while Swift still holds the note (240).
    func webView(
        _ webView: WKWebView,
        decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        let ours = action.navigationType == .other
            && action.request.url?.standardizedFileURL.path == Self.bundleURL()?.standardizedFileURL.path
        decisionHandler(ours && !isReady ? .allow : .cancel)
    }

    // MARK: - Outbound

    /// False when this page had already reported ready, which means it started over (240).
    @discardableResult
    func markReady() -> Bool {
        let first = !isReady
        isReady = true
        let queued = pendingCalls
        pendingCalls.removeAll()
        for call in queued { evaluate(call) }
        return first
    }

    /// Calls `window.paneHost.<method>(...)`.
    ///
    /// Arguments are JSON-encoded rather than interpolated: a note containing a backtick, a newline
    /// or `</script>` is completely ordinary, and string-concatenating one into a JS expression would
    /// break the editor on exactly the content people write.
    func call(
        _ method: String,
        _ arguments: [Any] = [],
        completion: (@MainActor () -> Void)? = nil
    ) {
        // A closure, not `map(Self.json)`: Swift 6.0, the floor Package.swift names, rejects the
        // bare reference to a main-actor static here. Newer compilers accept both (reported in #6).
        var arguments = arguments
        if method == "loadNote" {
            loadNumber += 1
            arguments.append(loadNumber)
        }
        let encoded = arguments.map { Self.json($0) }.joined(separator: ", ")
        let script = "window.paneHost && window.paneHost.\(method)(\(encoded)); true"
        enqueueOrEvaluate(.script(script), completion: completion)
    }

    /// Send pre-encoded switcher arguments as data. Large, distinct scripts retained memory
    /// in the host process after every query (228).
    func callJSON(
        _ method: String,
        _ jsonArguments: [String],
        completion: (@MainActor () -> Void)? = nil
    ) {
        let payload = "[" + jsonArguments.joined(separator: ",") + "]"
        enqueueOrEvaluate(.rows(method: method, payload: payload), completion: completion)
    }

    private func enqueueOrEvaluate(_ invocation: Invocation, completion: (@MainActor () -> Void)?) {
        let call = PendingCall(invocation: invocation, completion: completion)
        guard isReady else {
            pendingCalls.append(call)
            return
        }
        evaluate(call)
    }

    private func evaluate(_ call: PendingCall) {
        // Acknowledge only successful execution in the page. A failed call must never arm
        // actions on a replacement vault's rows (222, 225, 228).
        let completion = call.completion.map { callback in
            { @MainActor [weak self, weak webView] in
                guard let self, self.webView === webView else { return }
                callback()
            }
        }
        switch call.invocation {
        case .rows(let method, let payload):
            webView.callAsyncJavaScript(
                "window.paneHost[method](...JSON.parse(payload)); return true",
                arguments: ["method": method, "payload": payload], in: nil, in: .page
            ) { result in
                if case .success = result { completion?() }
            }
        case .script(let script):
            guard let completion else {
                webView.evaluateJavaScript(script, completionHandler: nil)
                return
            }
            webView.evaluateJavaScript(script) { _, error in
                if error == nil { completion() }
            }
        }
    }

    /// Waits for a no-op JS round-trip so any `postMessage` (such as a final `.edited` keystroke)
    /// already emitted by WebContent is delivered on `@MainActor` before draining a vault switch.
    /// Passes `false` on timeout or JS error so the caller keeps the old vault and focus intact (222).
    func flushPendingMessages(
        timeout: TimeInterval = 0.25,
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        guard isReady else {
            completion(true)
            return
        }
        var finished = false
        let finish: @MainActor (Bool) -> Void = { acknowledged in
            guard !finished else { return }
            finished = true
            completion(acknowledged)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
            MainActor.assumeIsolated { finish(false) }
        }
        webView.evaluateJavaScript("true") { [weak self, weak webView] _, error in
            finish(error == nil && webView != nil && self?.webView === webView)
        }
    }

    static func encode<T: Encodable>(_ value: T) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let text = String(data: data, encoding: .utf8)
        else {
            return "null"
        }
        return text
    }

    /// Encodes one argument. `JSONSerialization` needs a container at the top level, so scalars go
    /// through a single-element array and come back out.
    private static func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value], options: []),
              let text = String(data: data, encoding: .utf8),
              text.count >= 2
        else {
            return "null"
        }
        return String(text.dropFirst().dropLast())
    }

    /// What the next right-click menu starts with: guesses for this word, if it is one (256).
    func offerSpelling(
        for word: String, suggestions: @escaping (String) -> [String], learn: @escaping (String) -> Void
    ) {
        guard let web = webView as? ClickThroughWebView else { return }
        web.misspelledWord = word
        web.suggestionsFor = suggestions
        web.onLearnSpelling = learn
        web.onReplaceMisspelling = { [weak self] in self?.call("replaceMisspelling", [$0, $1]) }
    }

    func focusEditor() {
        call("focusEditor")
        // The web view has to be first responder before anything inside it can be, and summoning
        // does not go through a click that would set it.
        window?.makeFirstResponder(webView)
    }

    // MARK: - Dragging

    func setDragRegions(titleBar: CGRect, exclusions: [CGRect], close: CGRect) {
        dragOverlay.setRegions(titleBar: titleBar, exclusions: exclusions, viewHeight: bounds.height)
        closeButtonTopLeft = close
    }

    /// The close dot in screen coordinates, for decision 107's hover.
    ///
    /// Nil until the web layer has reported one, which is a real state: `reportDragRegions` runs
    /// after the first layout, and a hover read before then must simply not light the dot.
    /// **This override is on the wrong view to matter, and is kept only to say so.**
    ///
    /// `EditorWebView` is a container: the `WKWebView` is a *subview* of it (see `addSubview` in
    /// `init`), and AppKit asks `acceptsFirstMouse` of the view a click hit-tests to. That is the web
    /// view, never this one. Overriding it here changed nothing and was reported as still broken —
    /// the real answer is `ClickThroughWebView` at the bottom of this file.
    ///
    /// `NSView` returns false here, which is right for a document window — you click it to bring it
    /// forward, and you would not want that click also pressing whatever was under it. **A floating
    /// utility panel is the opposite case.** The pane is summoned over the app you are working in and
    /// deliberately never activates (decision 9); a click on ⌘K is a click on ⌘K, and spending it on
    /// focus means every action costs two clicks and the first one silently does nothing.
    ///
    /// Reported from use, and it presents exactly as AppKit swallowing the click: the button takes
    /// its pressed fill, because the page does receive the mouse-down (decision 107 measured that a
    /// click *is* delivered even when moves are not), and then nothing happens.
    ///
    /// **Not reproducible with synthetic events**, which is worth writing down rather than treating
    /// as doubt: a `CGEvent` posted at `cghidEventTap` enters below the window server's first-click
    /// arbitration, so a driver clicks straight through and always "passes". The harness cannot see
    /// this class of fault at all.
    ///
    /// Spotlight and Raycast both behave this way, and it is what makes a panel feel like a panel
    /// rather than a window.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Where the pointer is, in the page's own top-left coordinates — the inverse of the flip below.
    ///
    /// Decision 120: the page cannot find this out for itself. In Pane's real configuration a
    /// WKWebView receives no mouse events at all (decision 107 measured zero), so anything driven by
    /// `mouseenter`, `mouseover` or `:hover` is dead whenever the pane is doing its job — floating,
    /// unfocused, over the app you are working in. Swift already reads the pointer for `setHover`
    /// and the close dot; this hands the same read to the page so the tooltip can resolve it with
    /// `elementFromPoint`.
    func pointerInPage() -> CGPoint? {
        guard let window else { return nil }
        let inWindow = window.convertPoint(fromScreen: NSEvent.mouseLocation)
        let inView = convert(inWindow, from: nil)
        return CGPoint(x: inView.x, y: bounds.height - inView.y)
    }

    func closeButtonScreenRect() -> CGRect? {
        guard !closeButtonTopLeft.isEmpty, let window else { return nil }
        let flipped = CGRect(
            x: closeButtonTopLeft.minX,
            y: bounds.height - closeButtonTopLeft.maxY,
            width: closeButtonTopLeft.width,
            height: closeButtonTopLeft.height
        )
        return window.convertToScreen(convert(flipped, to: nil))
    }
}

/// A `WKWebView` whose first click acts instead of being spent on focusing the window.
///
/// `NSView` answers false here, which is right for a document window — you click it to bring it
/// forward, and that click should not also press whatever was under it. **A floating utility panel is
/// the opposite case.** The pane is summoned over the app you are working in and deliberately never
/// activates (decision 9), so a click on ⌘K is a click on ⌘K; spending it on focus makes every action
/// cost two clicks, with the first silently doing nothing.
///
/// Reported from use, and it presents exactly as AppKit swallowing the click: the button takes its
/// pressed fill — the page does receive the mouse-down, which decision 107 measured — and then
/// nothing happens.
///
/// **It has to be on this class and not on `EditorWebView`.** That one is a container and the web
/// view is its subview, so AppKit never asks it. The first attempt put the override there, changed
/// nothing, and the build came back reported as unfixed.
///
/// **Not reproducible with synthetic events**, which is worth writing down rather than treating as
/// doubt: a `CGEvent` posted at `cghidEventTap` enters below the window server's first-click
/// arbitration, so a driver clicks straight through and always passes. The harness cannot see this
/// class of fault at all — three runs with the unfocused precondition asserted said it was fine.
private final class ClickThroughWebView: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Pane's own short menu, built from WebKit's working items. Everything else goes, Reload first
    /// (240, 241). macOS adds Ask Siri, AutoFill and Services after this.
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        func item(_ name: String) -> NSMenuItem? {
            menu.items.first { $0.identifier?.rawValue == "WKMenuItemIdentifier\(name)" }
        }
        func own(_ title: String, _ action: Selector, like item: NSMenuItem?) -> NSMenuItem? {
            guard let item else { return nil }
            let made = NSMenuItem(title: title, action: action, keyEquivalent: "")
            made.target = self
            made.isEnabled = item.isEnabled
            return made
        }
        // Cut is ours because WebKit's has no documented identifier to find it by.
        let copy = item("Copy"), paste = item("Paste")
        let word = misspelledWord
        let guesses: [NSMenuItem?] = (word.isEmpty ? [] : suggestionsFor?(word) ?? []).map { guess in
            let made = NSMenuItem(title: guess, action: #selector(replaceFromMenu(_:)), keyEquivalent: "")
            made.target = self
            made.representedObject = [word, guess]
            let bold = NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)
            made.attributedTitle = NSAttributedString(string: guess, attributes: [.font: bold])
            return made
        }
        let learn: NSMenuItem? = word.isEmpty
            ? nil
            : NSMenuItem(title: "Learn Spelling", action: #selector(learnFromMenu(_:)), keyEquivalent: "")
        learn?.target = self
        learn?.representedObject = word
        let groups: [[NSMenuItem?]] = [
            guesses + [learn],
            [own("Cut", #selector(NSText.cut(_:)), like: copy), copy, paste,
             own("Paste as Plain Text", #selector(pastePlainFromMenu), like: paste)],
            [item("LookUp"), item("Translate")],
        ]
        menu.removeAllItems()
        for group in groups.map({ $0.compactMap { $0 } }) where !group.isEmpty {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            group.forEach(menu.addItem)
        }
    }

    /// The misspelled word the page found under this click, for the top of the menu (256).
    var misspelledWord = ""
    var suggestionsFor: ((String) -> [String])?
    var onReplaceMisspelling: ((_ word: String, _ replacement: String) -> Void)?
    var onLearnSpelling: ((String) -> Void)?

    @objc private func replaceFromMenu(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2 else { return }
        onReplaceMisspelling?(pair[0], pair[1])
    }

    @objc private func learnFromMenu(_ sender: NSMenuItem) {
        guard let word = sender.representedObject as? String else { return }
        onLearnSpelling?(word)
    }

    /// The page is told first, because a menu has no ⇧⌥⌘V keydown for it to see (218).
    @objc private func pastePlainFromMenu() {
        evaluateJavaScript("window.paneHost && window.paneHost.nextPasteIsPlain(); true") { [weak self] _, _ in
            NSApp.sendAction(#selector(NSTextView.pasteAsPlainText(_:)), to: self, from: nil)
        }
    }
}

/// Holds the `WKScriptMessageHandler` conformance so the web view does not retain the view that owns
/// it. `WKUserContentController` retains its handlers for the lifetime of the configuration, which
/// makes a direct conformance on `EditorWebView` an unbreakable cycle.
private final class MessageBridge: NSObject, WKScriptMessageHandler {
    @MainActor var onMessage: ((PaneMessage, _ load: Int?) -> Void)?

    func userContentController(
        _ controller: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        MainActor.assumeIsolated {
            guard let decoded = PaneMessage(body: message.body) else { return }
            onMessage?(decoded, ((message.body as? [String: Any])?["load"] as? NSNumber)?.intValue)
        }
    }
}

/// Makes the title bar draggable (rule 3) without stealing any other click.
///
/// `-webkit-app-region: drag` is in the CSS because the design's markup uses it, but it is an
/// Electron/Tauri extension and does nothing in a WKWebView. So the region is reported by the web
/// layer — which is the only place that knows where the buttons ended up after layout — and hit-tested
/// here. Everything outside it returns nil from `hitTest`, so clicks fall straight through to the web
/// view and text selection is untouched.
@MainActor
private final class DragOverlayView: NSView {

    /// Kept in the web layer's own coordinates — **top-left origin, CSS pixels** — and flipped at
    /// hit-test time against the current bounds.
    ///
    /// Flipping when the regions arrive was the obvious version and it is racy: the message is
    /// delivered asynchronously, so a pane that resized between the web layer measuring and Swift
    /// applying (which is exactly what opening the switcher does — the pane grows from note height to
    /// 500 pt) would flip against the wrong height. The draggable strip then lands hundreds of points
    /// down the note, so the title bar stops dragging and a band of body text starts.
    private var draggableTopLeft: [CGRect] = []

    func setRegions(titleBar: CGRect, exclusions: [CGRect], viewHeight: CGFloat) {
        guard !titleBar.isEmpty else {
            draggableTopLeft = []
            return
        }

        // The draggable strip is the title bar with the buttons punched out of it, expressed as the
        // horizontal gaps between them — the bar is one row, so subtracting rectangles reduces to
        // subtracting x-ranges.
        let sorted = exclusions
            .filter { $0.intersects(titleBar) }
            .sorted { $0.minX < $1.minX }

        var spans: [(CGFloat, CGFloat)] = []
        var cursor = titleBar.minX
        for box in sorted {
            if box.minX > cursor { spans.append((cursor, box.minX)) }
            cursor = max(cursor, box.maxX)
        }
        if cursor < titleBar.maxX { spans.append((cursor, titleBar.maxX)) }

        draggableTopLeft = spans.map { span in
            CGRect(x: span.0, y: titleBar.minY, width: span.1 - span.0, height: titleBar.height)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        let height = bounds.height
        let hit = draggableTopLeft.contains { region in
            let flipped = CGRect(
                x: region.minX,
                y: height - region.maxY,
                width: region.width,
                height: region.height
            )
            return flipped.contains(local)
        }
        return hit ? self : nil
    }

    /// Same reasoning as `EditorWebView`'s: dragging the pane by its title bar should not need the
    /// pane focused first. Without this the first drag on an unfocused pane only focuses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}
