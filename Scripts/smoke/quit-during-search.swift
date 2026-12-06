// Regression test for PLAN-0.8.0.md Step 1 / D4 (decision 222):
// "Quit with an unsaved edit while a 10k search runs."
//
// Launches an isolated copy of a scratch-stamped Pane.app against ~/Pane-scratch-bench/v10000
// (unique bundle ID, temp HOME/CFFIXED_USER_HOME, dedicated hotkey, NoteBackup + signal cleanup).
// Starts a 10k body-miss search in ⌘P (~8 s on v0.7.5), immediately closes ⌘P with Escape while
// the search is still executing, types an unsaved edit inside the 500 ms debounce, and terminates
// the app (applicationWillTerminate -> flush(.quitting) -> drain).
//
// Asserts BOTH:
//   1. The typed edit lands on disk (and for the draft case, the new draft file lands on disk).
//   2. Quit completes promptly (< 1,500 ms) rather than hitting the 2 s drain timeout.
//
// Usage:
//   swiftc -O -parse-as-library Scripts/smoke/quit-during-search.swift -o .build/bench/quit-during-search
//   .build/bench/quit-during-search --app .build/bench/Pane-opt-scratch.app --vault ~/Pane-scratch-bench/v10000

import ApplicationServices
import Cocoa
import Darwin

private func nowMs() -> Double { ProcessInfo.processInfo.systemUptime * 1000.0 }
private func sleepMs(_ ms: Int) { usleep(UInt32(max(0, ms)) * 1000) }
private func log(_ msg: String) {
    FileHandle.standardError.write(Data("  [d4-repro] \(msg)\n".utf8))
}

private struct ReproError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

private func realUserHomePath() -> String {
    if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
        return String(cString: dir)
    }
    return NSHomeDirectory()
}

private func isSymlink(_ path: String) -> Bool {
    var st = stat()
    return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
}

private func assertScratchApp(_ appURL: URL) throws {
    let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
    guard let data = try? Data(contentsOf: plistURL),
          let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          (plist["PaneScratchBuild"] as? Bool) == true else {
        throw ReproError(message: "REFUSING non-scratch bundle at \(appURL.path)")
    }
}

private func assertSafeVault(_ vaultURL: URL) throws {
    let allowedRaw = URL(fileURLWithPath: realUserHomePath())
        .appendingPathComponent("Pane-scratch-bench")
        .standardizedFileURL.path
    guard !isSymlink(allowedRaw) else { throw ReproError(message: "symlinked bench root") }
    var cur = vaultURL.standardizedFileURL
    while true {
        if isSymlink(cur.path) { throw ReproError(message: "symlink in vault path: \(cur.path)") }
        let parent = cur.deletingLastPathComponent()
        if parent.path == cur.path || cur.path == allowedRaw { break }
        cur = parent
    }
    let allowed = URL(fileURLWithPath: allowedRaw).resolvingSymlinksInPath().path
    let resolved = vaultURL.standardizedFileURL.resolvingSymlinksInPath().path
    guard resolved == allowed || resolved.hasPrefix(allowed + "/") else {
        throw ReproError(message: "REFUSING vault outside \(allowed): \(resolved)")
    }
    for bad in ["CloudDocs", "Mobile Documents", "Documents/Pane", "Application Support"] where resolved.contains(bad) {
        throw ReproError(message: "REFUSING forbidden vault path: \(resolved)")
    }
}

private func decodeCString(_ buf: [CChar]) -> String {
    String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

private func processPath(pid: pid_t) -> String? {
    var buf = [CChar](repeating: 0, count: 4096)
    let len = proc_pidpath(pid, &buf, UInt32(buf.count))
    return len > 0 ? decodeCString(buf) : nil
}

private func cpuTimeMs(pid: pid_t) -> Double {
    var info = rusage_info_v4()
    let r = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
        }
    }
    guard r == 0 else { return 0 }
    // Apple Silicon Mach timebase converts mach_absolute_time ticks to ns.
    var tb = mach_timebase_info_data_t()
    mach_timebase_info(&tb)
    let ticks = info.ri_user_time + info.ri_system_time
    return Double(ticks) * Double(tb.numer) / Double(tb.denom) / 1_000_000.0
}

private func allPids() -> [pid_t] {
    let count = proc_listallpids(nil, 0)
    guard count > 0 else { return [] }
    var pids = [pid_t](repeating: 0, count: Int(count) + 64)
    let actual = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    guard actual > 0 else { return [] }
    return Array(pids.prefix(Int(actual))).filter { $0 > 0 }
}

private func runTool(_ path: String, _ args: [String]) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = Pipe()
    try p.run()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else {
        throw ReproError(message: "\(path) failed with status \(p.terminationStatus)")
    }
}

private struct NoteBackup {
    let url: URL
    let data: Data
    let mtime: Date?
    let initialFiles: Set<String>

    static func captureNewest(in vault: URL) throws -> NoteBackup {
        let fm = FileManager.default
        let names = (try fm.contentsOfDirectory(atPath: vault.path)).filter { $0.hasSuffix(".md") }
        guard !names.isEmpty else { throw ReproError(message: "vault has no .md files") }
        var newestURL: URL?
        var newestDate = Date.distantPast
        for n in names {
            let u = vault.appendingPathComponent(n)
            let m = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if m > newestDate || (m == newestDate && n > (newestURL?.lastPathComponent ?? "")) {
                newestDate = m
                newestURL = u
            }
        }
        let target = newestURL!
        let data = try Data(contentsOf: target)
        let mtime = (try? fm.attributesOfItem(atPath: target.path))?[.modificationDate] as? Date
        return NoteBackup(url: target, data: data, mtime: mtime, initialFiles: Set(names))
    }

    func restore(in vault: URL) throws {
        let fm = FileManager.default
        let names = try fm.contentsOfDirectory(atPath: vault.path)
        for n in names where n.hasSuffix(".md") && !initialFiles.contains(n) {
            try fm.removeItem(at: vault.appendingPathComponent(n))
        }
        try data.write(to: url, options: .atomic)
        if let mtime {
            try fm.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
        }
    }
}

private final class CleanupCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var pane: IsolatedPane?
    private var backup: (vault: URL, backup: NoteBackup)?
    private var signalSources: [DispatchSourceSignal] = []

    func installSignalHandlers() {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        for sig in [SIGINT, SIGTERM] {
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .global(qos: .userInitiated))
            src.setEventHandler { [weak self] in
                self?.cleanupBestEffort()
                exit(128 + sig)
            }
            src.resume()
            signalSources.append(src)
        }
    }

    func register(pane: IsolatedPane, vault: URL, backup: NoteBackup) {
        lock.lock()
        self.pane = pane
        self.backup = (vault, backup)
        lock.unlock()
    }

    func finishAndRestore() throws {
        lock.lock()
        defer { lock.unlock() }
        let p = pane; pane = nil
        let b = backup; backup = nil
        p?.shutdownAndClean()
        if let b { try b.backup.restore(in: b.vault) }
    }

    func cleanupBestEffort() {
        lock.lock()
        defer { lock.unlock() }
        let p = pane; pane = nil
        let b = backup; backup = nil
        p?.shutdownAndClean()
        if let b {
            do { try b.backup.restore(in: b.vault) } catch { log("WARNING: restore failed: \(error)") }
        }
    }
}

private let cleanupCoordinator = CleanupCoordinator()

private final class IsolatedPane: @unchecked Sendable {
    private let lock = NSLock()
    private var cleaned = false
    let tempRoot: URL
    let appURL: URL
    let homeURL: URL
    let execPath: String
    var pid: pid_t = 0
    let hotkeyKeyCode: CGKeyCode = 49
    let hotkeyFlags: CGEventFlags = [.maskControl, .maskAlternate, .maskShift]

    init(sourceApp: URL, vault: URL, tag: String) throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("pane-d4-\(tag)-\(UUID().uuidString.prefix(8))")
        appURL = tempRoot.appendingPathComponent("Pane.app")
        execPath = appURL.appendingPathComponent("Contents/MacOS/Pane").path
        homeURL = tempRoot.appendingPathComponent("home")

        let support = homeURL.appendingPathComponent("Library/Application Support/Pane (Debug)")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try runTool("/usr/bin/ditto", [sourceApp.path, appURL.path])
        let bid = "dev.colemei.pane.d4repro.\(getpid()).\(tag)"
        try runTool("/usr/libexec/PlistBuddy", [
            "-c", "Set :CFBundleIdentifier \(bid)",
            appURL.appendingPathComponent("Contents/Info.plist").path,
        ])
        try runTool("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", appURL.path])

        let settings: [String: Any] = [
            "checkForUpdates": false,
            "launchAtLogin": false,
            "summonHotkey": "control+option+shift+space",
            "vaultPath": vault.path,
        ]
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: support.appendingPathComponent("settings.json"))
    }

    func launch() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !cleaned else { throw ReproError(message: "launch cancelled by shutdown") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = [
            "-n", "-g", "-a", appURL.path,
            "--env", "HOME=\(homeURL.path)",
            "--env", "CFFIXED_USER_HOME=\(homeURL.path)",
        ]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw ReproError(message: "open -n -g failed") }

        let target = URL(fileURLWithPath: execPath).resolvingSymlinksInPath().path
        let dl = nowMs() + 10_000
        while nowMs() < dl {
            for c in allPids() {
                if let path = processPath(pid: c),
                   URL(fileURLWithPath: path).resolvingSymlinksInPath().path == target {
                    self.pid = c
                    return
                }
            }
            usleep(5_000)
        }
        throw ReproError(message: "timed out finding launched Pane PID")
    }

    func terminateAndMeasureMs(fallbackCmdQ: () -> Void) throws -> Double {
        lock.lock()
        let p = pid
        lock.unlock()
        guard p > 0 else { return 0 }
        let t0 = nowMs()
        guard let app = NSRunningApplication(processIdentifier: p) else {
            throw ReproError(message: "NSRunningApplication not found for pid \(p); refusing raw SIGTERM")
        }
        if !app.terminate() {
            log("NSRunningApplication.terminate() returned false for pid \(p); posting ⌘Q")
            fallbackCmdQ()
        }
        // Poll kernel process existence (`kill(p, 0)`), never `NSRunningApplication.isTerminated`
        // which only updates when RunLoop.main spins.
        let dl = t0 + 15_000
        while kill(p, 0) == 0 && nowMs() < dl { usleep(5_000) }
        let elapsed = nowMs() - t0
        if kill(p, 0) == 0 {
            log("WARNING: pid \(p) still alive after 15s; sending SIGKILL")
            kill(p, SIGKILL)
            usleep(100_000)
        }
        lock.lock(); pid = 0; lock.unlock()
        return elapsed
    }

    func shutdownAndClean() {
        lock.lock()
        defer { lock.unlock() }
        cleaned = true
        if pid == 0 {
            let target = URL(fileURLWithPath: execPath).resolvingSymlinksInPath().path
            for c in allPids() {
                if let path = processPath(pid: c),
                   URL(fileURLWithPath: path).resolvingSymlinksInPath().path == target {
                    pid = c
                    break
                }
            }
        }
        let p = pid
        pid = 0
        if p > 0 {
            if let app = NSRunningApplication(processIdentifier: p) {
                app.terminate()
                let dl = nowMs() + 3000
                while kill(p, 0) == 0 && nowMs() < dl { usleep(20_000) }
                if kill(p, 0) == 0 { kill(p, SIGKILL); usleep(100_000) }
            } else {
                kill(p, SIGTERM); usleep(200_000); kill(p, SIGKILL)
            }
        }
        try? FileManager.default.removeItem(at: tempRoot)
    }
}

private final class Driver {
    let pid: pid_t
    let axApp: AXUIElement
    let source: CGEventSource
    let hotkeyKeyCode: CGKeyCode
    let hotkeyFlags: CGEventFlags

    init(pane: IsolatedPane) {
        pid = pane.pid
        axApp = AXUIElementCreateApplication(pane.pid)
        source = CGEventSource(stateID: .hidSystemState)!
        hotkeyKeyCode = pane.hotkeyKeyCode
        hotkeyFlags = pane.hotkeyFlags
        AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }

    func paneUp() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        return list.contains { w in
            guard (w[kCGWindowOwnerPID as String] as? Int32) == pid,
                  (w[kCGWindowLayer as String] as? Int) == 3,
                  let b = w[kCGWindowBounds as String] as? [String: Any],
                  let width = b["Width"] as? Double, let x = b["X"] as? Double else { return false }
            return width > 300 && x > -10000
        }
    }

    func postHotkey() {
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: hotkeyKeyCode, keyDown: down)!
            e.flags = hotkeyFlags
            e.post(tap: .cghidEventTap)
            if down { usleep(30_000) }
        }
    }

    func postKey(_ code: CGKeyCode, _ flags: CGEventFlags = []) {
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)!
            e.flags = flags
            e.postToPid(pid)
        }
    }

    func postUnicode(_ text: String, delayUs: useconds_t = 55_000) {
        for scalar in text.unicodeScalars {
            var chars = Array(String(scalar).utf16)
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)!
                e.flags = []
                e.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: &chars)
                e.postToPid(pid)
            }
            if delayUs > 0 { usleep(delayUs) }
        }
    }

    func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    func children(_ el: AXUIElement) -> [AXUIElement] {
        (attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    func role(_ el: AXUIElement) -> String { (attr(el, kAXRoleAttribute) as? String) ?? "" }
    func domClasses(_ el: AXUIElement) -> [String] { (attr(el, "AXDOMClassList") as? [String]) ?? [] }

    func findFirst(in root: AXUIElement, maxDepth: Int = 8, where pred: (AXUIElement) -> Bool) -> AXUIElement? {
        if pred(root) { return root }
        if maxDepth <= 0 { return nil }
        for c in children(root) {
            if let hit = findFirst(in: c, maxDepth: maxDepth - 1, where: pred) { return hit }
        }
        return nil
    }

    func webArea() -> AXUIElement? {
        guard let wins = attr(axApp, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
        for w in wins where (attr(w, kAXSubroleAttribute) as? String) == "AXSystemDialog" {
            if let wa = findFirst(in: w, maxDepth: 6, where: { self.role($0) == "AXWebArea" }) { return wa }
        }
        return nil
    }

    func waitForWebArea(timeoutMs: Double = 30_000) -> AXUIElement? {
        let dl = nowMs() + timeoutMs
        while nowMs() < dl {
            if let wa = webArea() { return wa }
            usleep(20_000)
        }
        return nil
    }

    func textArea(in web: AXUIElement) -> AXUIElement? {
        findFirst(in: web, maxDepth: 8, where: { self.role($0) == "AXTextArea" })
    }

    func charCount(_ ta: AXUIElement) -> Int? {
        (attr(ta, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue
    }

    func switcherDialog(in web: AXUIElement) -> AXUIElement? {
        findFirst(in: web, maxDepth: 5, where: { self.domClasses($0).contains("switcher") })
    }

    func switcherSearchInput(_ sw: AXUIElement) -> AXUIElement? {
        for c in children(sw) {
            if domClasses(c).contains("switcher__search") { return c }
        }
        return findFirst(in: sw, maxDepth: 5, where: { self.domClasses($0).contains("switcher__search") })
    }

    func switcherFooter(_ sw: AXUIElement) -> String {
        var texts: [String] = []
        for c in children(sw) {
            let r = role(c)
            let cls = domClasses(c)
            if r == "AXStaticText" {
                if let v = attr(c, kAXValueAttribute) as? String, !v.isEmpty { texts.append(v) }
            } else if cls.contains("switcher__footer") {
                for sc in children(c) {
                    if let v = attr(sc, kAXValueAttribute) as? String, !v.isEmpty { texts.append(v) }
                }
            }
        }
        return texts.joined(separator: " | ")
    }

    func setSearchValue(_ input: AXUIElement, _ value: String) -> Bool {
        AXUIElementSetAttributeValue(input, kAXValueAttribute as CFString, value as CFTypeRef) == .success
    }
}

private func runCase(appURL: URL, vaultURL: URL, draftMode: Bool) throws -> (passed: Bool, quitMs: Double, detail: String) {
    let backup = try NoteBackup.captureNewest(in: vaultURL)
    let tag = draftMode ? "draft" : "edit"
    let pane = try IsolatedPane(sourceApp: appURL, vault: vaultURL, tag: tag)
    cleanupCoordinator.register(pane: pane, vault: vaultURL, backup: backup)
    defer { cleanupCoordinator.cleanupBestEffort() }

    try pane.launch()
    let driver = Driver(pane: pane)
    guard let web = driver.waitForWebArea(timeoutMs: 30_000) else {
        throw ReproError(message: "AXWebArea did not become ready")
    }

    // Summon pane and wait for initial load + launch index refresh to settle so ⌘P is ready.
    driver.postHotkey()
    let sumDl = nowMs() + 10_000
    while !driver.paneUp() && nowMs() < sumDl { usleep(2_000) }
    guard driver.paneUp() else { throw ReproError(message: "pane did not summon") }
    sleepMs(250)

    var ta: AXUIElement?
    let taDl = nowMs() + 60_000
    while nowMs() < taDl {
        if let t = driver.textArea(in: driver.webArea() ?? web), (driver.charCount(t) ?? 0) > 100 {
            ta = t; break
        }
        usleep(50_000)
    }
    guard let ta else { throw ReproError(message: "editor text area never loaded full note (>100 chars)") }
    log("[\(tag)] initial note loaded (chars=\(driver.charCount(ta) ?? -1)); warming ⌘P on 10k vault...")
    driver.postKey(35, .maskCommand) // ⌘P
    var sw: AXUIElement?
    let warmDl = nowMs() + 60_000
    while nowMs() < warmDl {
        if let s = driver.switcherDialog(in: driver.webArea() ?? web) {
            let f = driver.switcherFooter(s)
            if f.contains("10000 notes") || f.contains("10,000 notes") {
                sw = s; break
            }
        }
        usleep(20_000)
    }
    guard let sw, let searchInput = driver.switcherSearchInput(sw) else {
        throw ReproError(message: "⌘P did not warm within 60s")
    }
    sleepMs(250)
    let cpuBefore = cpuTimeMs(pid: pane.pid)
    log("[\(tag)] ⌘P warm (searchRole=\(driver.role(searchInput)) cls=\(driver.domClasses(searchInput))); starting slow 10k search 'absentxyz'...")

    // Trigger an ~8 s body-miss search across all 10k notes in ⌘P's search field.
    _ = AXUIElementSetAttributeValue(searchInput, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    let setOk = driver.setSearchValue(searchInput, "absentxy")
    sleepMs(50)
    driver.postUnicode("z", delayUs: 55_000)
    // Wait until Pane starts burning CPU (>150 ms of user+sys CPU) so we know the ~8 s search is
    // genuinely executing on the vault/index queue before we close ⌘P and type into the note.
    let searchVal = (driver.attr(searchInput, kAXValueAttribute) as? String) ?? "<nil>"
    let cpuDl = nowMs() + 3_000
    var cpuDelta = 0.0
    while nowMs() < cpuDl {
        cpuDelta = cpuTimeMs(pid: pane.pid) - cpuBefore
        if cpuDelta >= 150.0 { break }
        usleep(20_000)
    }
    log("[\(tag)] searchInput='\(searchVal)' setOk=\(setOk) paneCPUΔ=\(String(format: "%.0f", cpuDelta))ms")
    guard cpuDelta >= 150.0 else {
        throw ReproError(message: "10k search did not start running in Pane (searchInput='\(searchVal)' cpuDelta=\(cpuDelta)ms)")
    }

    // Close ⌘P with Escape while the 10k search is still running in Swift!
    driver.postKey(53) // Esc
    sleepMs(80)

    let sentinel = draftMode ? "D4DRAFTOK9" : "Q7Z9"
    if draftMode {
        // ⌘N opens a brand-new unsaved draft; warm-up Backspace (LAB 2026-09-01).
        driver.postKey(45, .maskCommand) // ⌘N
        sleepMs(180)
        driver.postKey(51) // Backspace warm-up
        sleepMs(80)
    }

    let activeTA = driver.textArea(in: driver.webArea() ?? web) ?? ta
    driver.postUnicode(sentinel, delayUs: 55_000)

    let typeDl = nowMs() + 3_000
    var landedInAX = false
    while nowMs() < typeDl {
        if let val = driver.attr(activeTA, kAXValueAttribute) as? String, val.contains(sentinel) {
            landedInAX = true
            break
        }
        usleep(5_000)
    }
    guard landedInAX else {
        let preview = (driver.attr(activeTA, kAXValueAttribute) as? String ?? "").prefix(60)
        throw ReproError(message: "typed sentinel '\(sentinel)' did not land in editor AX (visible='\(preview)')")
    }

    // Prove BOTH preconditions immediately before terminating:
    //   1. The 500 ms debounce has NOT already flushed `sentinel` to disk.
    //   2. Pane is still actively burning CPU (the 10k search is still running at quit time).
    let fm = FileManager.default
    if draftMode {
        let preFiles = Set((try fm.contentsOfDirectory(atPath: vaultURL.path)).filter { $0.hasSuffix(".md") })
        let preCreated = preFiles.subtracting(backup.initialFiles)
        guard preCreated.isEmpty else {
            throw ReproError(message: "precondition failed: draft already flushed before quit (\(preCreated.count) new files)")
        }
    } else {
        let preText = (try? String(contentsOf: backup.url, encoding: .utf8)) ?? ""
        guard !preText.contains(sentinel) else {
            throw ReproError(message: "precondition failed: edit already flushed to disk before quit (debounce expired)")
        }
    }
    let cpuPre1 = cpuTimeMs(pid: pane.pid)
    sleepMs(40)
    let cpuPre2 = cpuTimeMs(pid: pane.pid)
    let activeSearchCpu = cpuPre2 - cpuPre1
    guard activeSearchCpu >= 15.0 else {
        throw ReproError(message: "precondition failed: 10k search already finished before quit (cpuΔ40ms=\(String(format: "%.1f", activeSearchCpu))ms)")
    }

    // Immediately terminate while inside the 500 ms debounce AND while the ~8 s search is running!
    log("[\(tag)] typed '\(sentinel)' (not yet on disk, activeSearchCPU40ms=\(String(format: "%.0f", activeSearchCpu))ms); terminating...")
    let quitMs = try pane.terminateAndMeasureMs { driver.postKey(12, .maskCommand) }
    sleepMs(100)

    // Verify directly on disk, then clean up and restore fixture cleanly.
    let outcome: (passed: Bool, quitMs: Double, detail: String)
    if draftMode {
        let nowFiles = Set((try fm.contentsOfDirectory(atPath: vaultURL.path)).filter { $0.hasSuffix(".md") })
        let created = nowFiles.subtracting(backup.initialFiles)
        var found = false
        for name in created {
            let text = (try? String(contentsOf: vaultURL.appendingPathComponent(name), encoding: .utf8)) ?? ""
            if text.contains(sentinel) { found = true; break }
        }
        let fastEnough = quitMs < 1500.0
        let detail = "draftOnDisk=\(found) newFiles=\(created.count) quitMs=\(String(format: "%.0f", quitMs))"
        outcome = (found && fastEnough, quitMs, detail)
    } else {
        let text = (try? String(contentsOf: backup.url, encoding: .utf8)) ?? ""
        let found = text.contains(sentinel)
        let fastEnough = quitMs < 1500.0
        let detail = "editOnDisk=\(found) quitMs=\(String(format: "%.0f", quitMs))"
        outcome = (found && fastEnough, quitMs, detail)
    }
    try cleanupCoordinator.finishAndRestore()
    return outcome
}

@main
@MainActor
struct QuitDuringSearchMain {
    static func main() {
        cleanupCoordinator.installSignalHandlers()
        guard AXIsProcessTrusted() else {
            FileHandle.standardError.write(Data("error: terminal not trusted for Accessibility\n".utf8))
            exit(2)
        }
        let args = Array(CommandLine.arguments.dropFirst())
        var appPath = ".build/bench/Pane-opt-scratch.app"
        var vaultPath = "~/Pane-scratch-bench/v10000"
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--app": i += 1; appPath = args[i]
            case "--vault": i += 1; vaultPath = args[i]
            default:
                FileHandle.standardError.write(Data("unknown option: \(args[i])\n".utf8))
                exit(2)
            }
            i += 1
        }
        let appURL = URL(fileURLWithPath: appPath)
        let vaultURL = URL(fileURLWithPath: (vaultPath as NSString).expandingTildeInPath)

        do {
            try assertScratchApp(appURL)
            try assertSafeVault(vaultURL)
            let editRes = try runCase(appURL: appURL, vaultURL: vaultURL, draftMode: false)
            print("  \(editRes.passed ? "✓" : "✗") existing-note edit + quit during 10k search: \(editRes.detail)")
            let draftRes = try runCase(appURL: appURL, vaultURL: vaultURL, draftMode: true)
            print("  \(draftRes.passed ? "✓" : "✗") ⌘N draft + quit during 10k search: \(draftRes.detail)")
            if editRes.passed && draftRes.passed {
                print("PASS: saves landed on disk ahead of 10k search")
                exit(0)
            } else {
                print("FAIL: unsaved edit lost or quit blocked by 10k search")
                exit(1)
            }
        } catch {
            FileHandle.standardError.write(Data("d4-repro error: \(error)\n".utf8))
            exit(2)
        }
    }
}
