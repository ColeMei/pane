// Live debug Pane.app benchmark driver for v0.8.0 budgets (PLAN-0.8.0.md section 2).
//
// Safety invariants enforced before launching anything:
//   1. Source app bundle MUST carry PaneScratchBuild == true (built with Scripts/build-app.sh --debug).
//   2. Target vault path MUST resolve strictly inside ~/Pane-scratch-bench and never iCloud Drive.
//   3. Each run copies build/Pane.app to a unique temp directory with its own CFBundleIdentifier,
//      ad-hoc signature, temporary HOME/CFFIXED_USER_HOME, dedicated hotkey, and checkForUpdates=false.
//      It never reads or modifies ~/Library/Application Support/Pane or Pane (Debug).
//
// Memory accounting reuses work Mac's method (docs/compare/v0.8-performance-evidence.zip):
//   - Kernel ri_phys_footprint via proc_pid_rusage(RUSAGE_INFO_V4), in MiB.
//   - Resource coalition membership via proc_pidinfo(PROC_PIDCOALITIONINFO).
//   - Reported two ways: 4-process budget (Pane + WebContent + GPU + Networking) and full coalition.
//   - Cross-checked against `vmmap --summary` on the Pane main process.

import Cocoa
import Darwin
import ApplicationServices
import SQLite3

// Coordinate shutdown and fixture restoration on both normal exit and SIGINT/SIGTERM so
// interrupting a run during a 60 s wait or query loop never leaves an orphan app or edited note.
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
                self?.handleSignal(sig)
            }
            src.resume()
            signalSources.append(src)
        }
    }

    func register(pane: IsolatedPane, vault: URL? = nil, backup: NoteBackup? = nil) {
        lock.lock()
        self.pane = pane
        if let vault, let backup {
            self.backup = (vault, backup)
        } else {
            self.backup = nil
        }
        lock.unlock()
    }

    /// Shuts down the active pane, runs optional post-shutdown disk inspection, restores the
    /// backed-up fixture, and disarms signal restoration — all under one lock so normal exit
    /// and a concurrent signal cannot race or leave the fixture mutated.
    func finishAndRestore(afterShutdown: (() -> Void)? = nil) throws {
        lock.lock()
        defer { lock.unlock() }
        let p = pane; pane = nil
        let b = backup; backup = nil
        p?.shutdownAndClean()
        afterShutdown?()
        if let b {
            try b.backup.restore(in: b.vault)
        }
    }

    func cleanupBestEffort() {
        lock.lock()
        defer { lock.unlock() }
        let p = pane; pane = nil
        let b = backup; backup = nil
        p?.shutdownAndClean()
        if let b {
            do {
                try b.backup.restore(in: b.vault)
            } catch {
                logErr("WARNING: failed to restore fixture \(b.backup.url.path): \(error)")
            }
        }
    }

    private func handleSignal(_ sig: Int32) -> Never {
        cleanupBestEffort()
        exit(128 + sig)
    }
}

private let cleanupCoordinator = CleanupCoordinator()

private func installSignalCleanup() {
    cleanupCoordinator.installSignalHandlers()
}

// MARK: - Low-level kernel memory and coalition accounting

private let PROC_PIDCOALITIONINFO_FLAVOR: Int32 = 20

private struct RawCoalitionInfo {
    var resourceID: UInt64 = 0
    var jetsamID: UInt64 = 0
    var reserved0: UInt64 = 0
    var reserved1: UInt64 = 0
    var reserved2: UInt64 = 0
}

private func coalitionID(pid: pid_t) -> UInt64? {
    var info = RawCoalitionInfo()
    let size = Int32(MemoryLayout<RawCoalitionInfo>.size)
    return proc_pidinfo(pid, PROC_PIDCOALITIONINFO_FLAVOR, 0, &info, size) == size ? info.resourceID : nil
}

private func footprintMiB(pid: pid_t) -> Double? {
    var info = rusage_info_v4()
    let r = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
        }
    }
    return r == 0 ? Double(info.ri_phys_footprint) / 1_048_576.0 : nil
}

private func decodeCString(_ buf: [CChar]) -> String {
    let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
}

private func processPath(pid: pid_t) -> String? {
    var buf = [CChar](repeating: 0, count: 4096)
    let len = proc_pidpath(pid, &buf, UInt32(buf.count))
    guard len > 0 else { return nil }
    return decodeCString(buf)
}

private func processName(pid: pid_t) -> String {
    if let p = processPath(pid: pid) {
        return URL(fileURLWithPath: p).lastPathComponent
    }
    var buf = [CChar](repeating: 0, count: 256)
    proc_name(pid, &buf, UInt32(buf.count))
    return decodeCString(buf)
}

private func allPids() -> [pid_t] {
    let count = proc_listallpids(nil, 0)
    guard count > 0 else { return [] }
    var pids = [pid_t](repeating: 0, count: Int(count) + 64)
    let actual = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    guard actual > 0 else { return [] }
    return Array(pids.prefix(Int(actual))).filter { $0 > 0 }
}

private struct ProcessMemory: Codable {
    var pid: Int32
    var name: String
    var footprintMiB: Double
}

private struct MemorySnapshot: Codable {
    var paneMiB: Double
    var webContentMiB: Double
    var gpuMiB: Double
    var networkingMiB: Double
    var fourProcessMiB: Double
    var coalitionMiB: Double
    var coalitionCount: Int
    var members: [ProcessMemory]
}

private func sampleMemory(rootPid: pid_t) -> MemorySnapshot? {
    guard let cid = coalitionID(pid: rootPid) else { return nil }
    var members: [ProcessMemory] = []
    var pane = 0.0, web = 0.0, gpu = 0.0, net = 0.0, total = 0.0

    for p in allPids() {
        guard coalitionID(pid: p) == cid, let mib = footprintMiB(pid: p) else { continue }
        let name = processName(pid: p)
        members.append(ProcessMemory(pid: p, name: name, footprintMiB: mib))
        total += mib
        if p == rootPid {
            pane += mib
        } else if name.contains("WebContent") {
            web += mib
        } else if name.contains("WebKit.GPU") {
            gpu += mib
        } else if name.contains("WebKit.Networking") {
            net += mib
        }
    }
    members.sort { $0.pid < $1.pid }
    return MemorySnapshot(
        paneMiB: pane,
        webContentMiB: web,
        gpuMiB: gpu,
        networkingMiB: net,
        fourProcessMiB: pane + web + gpu + net,
        coalitionMiB: total,
        coalitionCount: members.count,
        members: members
    )
}

private func vmmapFootprintString(pid: pid_t) -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/vmmap")
    p.arguments = ["--summary", String(pid)]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = Pipe()
    do {
        try p.run()
        p.waitUntilExit()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Physical footprint:") {
                return trimmed.replacingOccurrences(of: "Physical footprint:", with: "").trimmingCharacters(in: .whitespaces)
            }
        }
    } catch {}
    return nil
}

// MARK: - Timing and statistics

private func nowMs() -> Double { ProcessInfo.processInfo.systemUptime * 1000.0 }
private func sleepMs(_ ms: Int) { usleep(UInt32(max(0, ms)) * 1000) }

private func median(_ values: [Double]) -> Double {
    let s = values.sorted()
    guard !s.isEmpty else { return 0 }
    let mid = s.count / 2
    return s.count % 2 == 1 ? s[mid] : (s[mid - 1] + s[mid]) / 2.0
}

private func percentile(_ values: [Double], _ p: Double) -> Double {
    let s = values.sorted()
    guard !s.isEmpty else { return 0 }
    if s.count == 1 { return s[0] }
    let idx = min(s.count - 1, max(0, Int(ceil(p * Double(s.count))) - 1))
    return s[idx]
}

private struct BenchError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

private func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("app-bench error: \(msg)\n".utf8))
    exit(1)
}

private func logErr(_ msg: String) {
    FileHandle.standardError.write(Data("  [app-bench] \(msg)\n".utf8))
}

private func emitJSON<T: Encodable>(_ value: T) {
    let enc = JSONEncoder()
    enc.outputFormatting = [.sortedKeys]
    guard let data = try? enc.encode(value), let text = String(data: data, encoding: .utf8) else {
        fail("JSON encoding failed")
    }
    print(text)
}

// MARK: - Safety guards

private func assertScratchApp(_ appURL: URL) {
    let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
    guard let data = try? Data(contentsOf: plistURL),
          let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          let scratch = plist["PaneScratchBuild"] as? Bool,
          scratch == true else {
        fail("REFUSING non-debug bundle at \(appURL.path) — Info.plist must carry PaneScratchBuild=true (build with Scripts/build-app.sh --debug)")
    }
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

private func assertNoSymlinksInVault(_ vault: URL) {
    guard let dir = opendir(vault.path) else {
        fail("cannot open vault directory: \(vault.path)")
    }
    defer { closedir(dir) }
    while let entry = readdir(dir) {
        let dtype = entry.pointee.d_type
        if dtype == DT_LNK || dtype == DT_UNKNOWN {
            let name = withUnsafePointer(to: entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN)) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            if dtype == DT_LNK || isSymlink(vault.appendingPathComponent(name).path) {
                fail("REFUSING symlinked entry inside bench vault \(vault.path): \(name)")
            }
        }
    }
}

private func assertSafeVault(_ vaultURL: URL) {
    let allowedRaw = URL(fileURLWithPath: realUserHomePath())
        .appendingPathComponent("Pane-scratch-bench")
        .standardizedFileURL
        .path
    if isSymlink(allowedRaw) {
        fail("REFUSING symlinked bench root: \(allowedRaw)")
    }
    var cur = vaultURL.standardizedFileURL
    while true {
        if isSymlink(cur.path) {
            fail("REFUSING symlink component in vault path: \(cur.path)")
        }
        let parent = cur.deletingLastPathComponent()
        if parent.path == cur.path || cur.path == allowedRaw { break }
        cur = parent
    }
    let allowed = URL(fileURLWithPath: allowedRaw).resolvingSymlinksInPath().path
    let resolved = vaultURL.standardizedFileURL.resolvingSymlinksInPath().path
    guard resolved == allowed || resolved.hasPrefix(allowed + "/") else {
        fail("REFUSING vault outside \(allowed): \(resolved)")
    }
    for bad in ["CloudDocs", "Mobile Documents", "Documents/Pane", "Application Support"] where resolved.contains(bad) {
        fail("REFUSING forbidden vault path: \(resolved)")
    }
    assertNoSymlinksInVault(URL(fileURLWithPath: resolved))
}

// MARK: - Host / display environment

private struct DisplayInfo: Codable {
    var widthPx: Int
    var heightPx: Int
    var widthPt: Int
    var heightPt: Int
    var scale: Double
    var kind: String
    var isMain: Bool
}

private struct HostEnv: Codable {
    var kind: String
    var hwModel: String
    var ramGiB: Double
    var macOSVersion: String
    var displays: [DisplayInfo]
}

private func sysctlString(_ name: String) -> String {
    var size = 0
    sysctlbyname(name, nil, &size, nil, 0)
    guard size > 0 else { return "unknown" }
    var buf = [CChar](repeating: 0, count: size)
    sysctlbyname(name, &buf, &size, nil, 0)
    return decodeCString(buf)
}

@MainActor
private func collectHostEnv() -> HostEnv {
    let _ = NSApplication.shared
    let displays: [DisplayInfo] = NSScreen.screens.enumerated().map { idx, screen in
        let scale = Double(screen.backingScaleFactor)
        let wPt = Int(round(screen.frame.width))
        let hPt = Int(round(screen.frame.height))
        let wPx = Int(round(screen.frame.width * screen.backingScaleFactor))
        let hPx = Int(round(screen.frame.height * screen.backingScaleFactor))
        let kind = scale >= 2.0 ? "\(Int(scale))x Retina" : "\(Int(scale))x"
        return DisplayInfo(
            widthPx: wPx,
            heightPx: hPx,
            widthPt: wPt,
            heightPt: hPt,
            scale: scale,
            kind: kind,
            isMain: idx == 0
        )
    }
    let ramGiB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0
    let osVer = ProcessInfo.processInfo.operatingSystemVersionString
    return HostEnv(
        kind: "host_env",
        hwModel: sysctlString("hw.model"),
        ramGiB: ramGiB,
        macOSVersion: osVer,
        displays: displays
    )
}

// MARK: - Isolated debug Pane instance

private func isProcessAlive(_ pid: pid_t) -> Bool {
    guard pid > 0 else { return false }
    if kill(pid, 0) == 0 { return true }
    return errno == EPERM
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
        let err = String(data: (p.standardError as! Pipe).fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        throw NSError(domain: "app-bench", code: Int(p.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "\(path) failed: \(err)"])
    }
}

private final class IsolatedPane {
    private let shutdownLock = NSLock()
    private var cleaned = false
    let tempRoot: URL
    let appURL: URL
    let execPath: String
    let homeURL: URL
    let vaultURL: URL
    let paintLogURL: URL
    private(set) var pid: pid_t = 0
    let hotkeyKeyCode: CGKeyCode = 49 // Space
    let hotkeyFlags: CGEventFlags = [.maskControl, .maskAlternate, .maskShift]
    let hotkeySetting = "control+option+shift+space"

    init(sourceApp: URL, vault: URL, tag: String) throws {
        assertScratchApp(sourceApp)
        assertSafeVault(vault)
        self.vaultURL = vault

        let unique = "pane-bench-\(getpid())-\(tag)-\(UInt32.random(in: 1000...9999))"
        tempRoot = URL(fileURLWithPath: "/tmp").appendingPathComponent(unique)
        appURL = tempRoot.appendingPathComponent("Pane.app")
        execPath = appURL.appendingPathComponent("Contents/MacOS/Pane").path
        homeURL = tempRoot.appendingPathComponent("home")
        paintLogURL = tempRoot.appendingPathComponent("switcher-paint.jsonl")

        let fm = FileManager.default
        let support = homeURL.appendingPathComponent("Library/Application Support/Pane (Debug)")
        try fm.createDirectory(at: support, withIntermediateDirectories: true)

        try runTool("/usr/bin/ditto", [sourceApp.path, appURL.path])
        let bid = "dev.colemei.pane.bench.\(getpid()).\(tag)"
        try runTool("/usr/libexec/PlistBuddy", [
            "-c", "Set :CFBundleIdentifier \(bid)",
            appURL.appendingPathComponent("Contents/Info.plist").path,
        ])
        try runTool("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", appURL.path])

        let settings: [String: Any] = [
            "checkForUpdates": false,
            "launchAtLogin": false,
            "summonHotkey": hotkeySetting,
            "vaultPath": vault.path,
        ]
        let settingsData = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
        try settingsData.write(to: support.appendingPathComponent("settings.json"))
    }

    /// Launches the isolated copy via LaunchServices (`open -n -g`) so it gets its own coalition.
    /// Serialized with `shutdownAndClean()` so a signal during LaunchServices startup cannot
    /// delete `tempRoot` before the child PID is discovered and terminated.
    /// Returns monotonic launch start timestamp (ms) and PID discovery latency (ms).
    func launch() throws -> (launchStartMs: Double, pidReadyMs: Double) {
        shutdownLock.lock()
        defer { shutdownLock.unlock() }
        guard !cleaned else {
            throw BenchError(message: "launch cancelled by shutdown")
        }
        let t0 = nowMs()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = [
            "-n", "-g", "-a", appURL.path,
            "--env", "HOME=\(homeURL.path)",
            "--env", "CFFIXED_USER_HOME=\(homeURL.path)",
            "--env", "PANE_BENCH_PAINT_LOG=\(paintLogURL.path)",
        ]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw NSError(domain: "app-bench", code: Int(p.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "open -n -g failed"])
        }

        let targetPath = URL(fileURLWithPath: execPath).resolvingSymlinksInPath().path
        let deadline = nowMs() + 10_000
        while nowMs() < deadline {
            for candidate in allPids() {
                if let path = processPath(pid: candidate),
                   URL(fileURLWithPath: path).resolvingSymlinksInPath().path == targetPath {
                    self.pid = candidate
                    return (t0, nowMs() - t0)
                }
            }
            usleep(5_000)
        }
        throw NSError(domain: "app-bench", code: 2, userInfo: [NSLocalizedDescriptionKey: "timed out finding launched Pane PID"])
    }

    func terminateProcessOnly() {
        shutdownLock.lock()
        defer { shutdownLock.unlock() }
        if pid == 0 {
            let targetPath = URL(fileURLWithPath: execPath).resolvingSymlinksInPath().path
            for candidate in allPids() {
                if let path = processPath(pid: candidate),
                   URL(fileURLWithPath: path).resolvingSymlinksInPath().path == targetPath {
                    pid = candidate
                    break
                }
            }
        }
        if pid > 0 {
            if let app = NSRunningApplication(processIdentifier: pid) {
                app.terminate()
                let deadline = nowMs() + 5_000
                while isProcessAlive(pid) && nowMs() < deadline { usleep(10_000) }
                if isProcessAlive(pid) {
                    kill(pid, SIGKILL)
                    let killDl = nowMs() + 1_000
                    while isProcessAlive(pid) && nowMs() < killDl { usleep(10_000) }
                }
            } else {
                kill(pid, SIGTERM)
                let deadline = nowMs() + 2_000
                while isProcessAlive(pid) && nowMs() < deadline { usleep(10_000) }
                if isProcessAlive(pid) {
                    kill(pid, SIGKILL)
                    usleep(100_000)
                }
            }
            // Wait briefly for WebKit XPC helpers to wind down.
            usleep(200_000)
            pid = 0
        }
    }

    func shutdownAndClean() {
        terminateProcessOnly()
        shutdownLock.lock()
        defer { shutdownLock.unlock() }
        cleaned = true
        try? FileManager.default.removeItem(at: tempRoot)
    }

    deinit {
        shutdownAndClean()
    }
}

// MARK: - Note preservation for mutating tests (warm summon / 1 MiB typing)

private struct NoteBackup {
    let url: URL
    let data: Data
    let mtime: Date?
    let initialFiles: Set<String>

    static func captureNewest(in vault: URL) throws -> NoteBackup {
        let fm = FileManager.default
        let names = (try fm.contentsOfDirectory(atPath: vault.path)).filter { $0.hasSuffix(".md") }
        guard !names.isEmpty else { fail("vault \(vault.path) has no .md files") }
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
        let attrs = try? fm.attributesOfItem(atPath: target.path)
        let mtime = attrs?[.modificationDate] as? Date
        return NoteBackup(url: target, data: data, mtime: mtime, initialFiles: Set(names))
    }

    func countAddedXOnDisk() -> Int {
        guard let after = try? String(contentsOf: url, encoding: .utf8),
              let before = String(data: data, encoding: .utf8) else { return -1 }
        return after.filter { $0 == "x" }.count - before.filter { $0 == "x" }.count
    }

    func restore(in vault: URL) throws {
        let fm = FileManager.default
        // Remove any stray files created during the run (inside ~/Pane-scratch-bench only).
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

// MARK: - Window, AX, and synthetic event driver

private final class PaneDriver {
    let pid: pid_t
    let axApp: AXUIElement
    let source: CGEventSource
    let hotkeyKeyCode: CGKeyCode
    let hotkeyFlags: CGEventFlags

    init(pane: IsolatedPane) {
        self.pid = pane.pid
        self.axApp = AXUIElementCreateApplication(pane.pid)
        self.source = CGEventSource(stateID: .hidSystemState)!
        self.hotkeyKeyCode = pane.hotkeyKeyCode
        self.hotkeyFlags = pane.hotkeyFlags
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
                  let width = b["Width"] as? Double,
                  let x = b["X"] as? Double else { return false }
            return width > 300 && x > -10_000
        }
    }

    func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    func paneWindow() -> AXUIElement? {
        for w in (attr(axApp, kAXWindowsAttribute) as? [AXUIElement]) ?? []
            where attr(w, kAXSubroleAttribute) as? String == "AXSystemDialog" {
            return w
        }
        return nil
    }

    func webArea() -> AXUIElement? {
        func walk(_ el: AXUIElement, _ depth: Int) -> AXUIElement? {
            if depth > 8 { return nil }
            if attr(el, kAXRoleAttribute) as? String == "AXWebArea" { return el }
            for k in (attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                if let hit = walk(k, depth + 1) { return hit }
            }
            return nil
        }
        return paneWindow().flatMap { walk($0, 0) }
    }

    func waitForWebArea(timeoutMs: Double = 15_000) -> AXUIElement? {
        let deadline = nowMs() + timeoutMs
        while nowMs() < deadline {
            AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            if let w = webArea() { return w }
            usleep(5_000)
        }
        return nil
    }

    func textArea(in web: AXUIElement) -> AXUIElement? {
        func walk(_ el: AXUIElement, _ depth: Int) -> AXUIElement? {
            if depth > 5 { return nil }
            if attr(el, kAXRoleAttribute) as? String == "AXTextArea" { return el }
            for k in (attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                if let hit = walk(k, depth + 1) { return hit }
            }
            return nil
        }
        return walk(web, 0)
    }

    func charCount(_ ta: AXUIElement) -> Int? {
        if let n = attr(ta, kAXNumberOfCharactersAttribute) as? Int { return n }
        if let s = attr(ta, kAXValueAttribute) as? String { return s.count }
        return nil
    }

    func switcherDialog(in web: AXUIElement) -> AXUIElement? {
        for k in (attr(web, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
            if ((attr(k, "AXDOMClassList") as? [String]) ?? []).contains("switcher") {
                return k
            }
        }
        return nil
    }

    func switcherSearchInput(_ sw: AXUIElement) -> AXUIElement? {
        for k in (attr(sw, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
            if ((attr(k, "AXDOMClassList") as? [String]) ?? []).contains("switcher__search") {
                return k
            }
        }
        return nil
    }

    func setSearchValue(_ search: AXUIElement, _ value: String) -> Bool {
        AXUIElementSetAttributeValue(search, kAXValueAttribute as CFString, value as CFTypeRef) == .success
    }

    struct SwitcherStatus {
        var footer: String
        var noResults: String?
        var listChildCount: Int
        var hasSelectableRow: Bool
        var firstRowText: String?
    }

    private func gatherStaticText(_ el: AXUIElement, maxDepth: Int = 3) -> String {
        var parts: [String] = []
        func walk(_ node: AXUIElement, _ d: Int) {
            if d > maxDepth { return }
            if attr(node, kAXRoleAttribute) as? String == "AXStaticText" {
                if let t = attr(node, kAXTitleAttribute) as? String, !t.isEmpty {
                    parts.append(t)
                }
                if let v = attr(node, kAXValueAttribute) as? String, !v.isEmpty {
                    parts.append(v)
                }
            }
            for c in (attr(node, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                walk(c, d + 1)
            }
        }
        walk(el, 0)
        return parts.joined(separator: " ")
    }

    /// Reads switcher footer, zero-results text, child count, and first rendered row text in O(1)
    /// without materializing all children of a 10,000-row AXList.
    func switcherStatus(_ sw: AXUIElement) -> SwitcherStatus {
        let kids = (attr(sw, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        var footerParts: [String] = []
        var listEl: AXUIElement?
        for k in kids {
            let role = attr(k, kAXRoleAttribute) as? String ?? ""
            if role == "AXStaticText", let v = attr(k, kAXValueAttribute) as? String, !v.isEmpty {
                footerParts.append(v)
            } else if ((attr(k, "AXDOMClassList") as? [String]) ?? []).contains("switcher__list") {
                listEl = k
            }
        }
        let footer = footerParts.joined(separator: " | ")
        guard let listEl else {
            return SwitcherStatus(footer: footer, noResults: nil, listChildCount: 0, hasSelectableRow: false, firstRowText: nil)
        }

        var count: CFIndex = 0
        let hasCount = AXUIElementGetAttributeValueCount(listEl, kAXChildrenAttribute as CFString, &count) == .success
        let childCount = hasCount ? Int(count) : 0

        if !footer.isEmpty {
            // Inspect only the first 2 list children (index 0 may be a band header like "Today",
            // index 1 the first selectable `.switcher__row` option) in O(1) time.
            var hasRow = false
            var firstText: String? = nil
            if childCount > 0 {
                var slice: CFArray?
                if AXUIElementCopyAttributeValues(listEl, kAXChildrenAttribute as CFString, 0, min(childCount, 2), &slice) == .success,
                   let arr = slice as? [AXUIElement] {
                    var texts: [String] = []
                    for item in arr {
                        let classes = (attr(item, "AXDOMClassList") as? [String]) ?? []
                        let text = gatherStaticText(item, maxDepth: 3)
                        if classes.contains("switcher__row") && !text.isEmpty {
                            hasRow = true
                        }
                        if !text.isEmpty { texts.append(text) }
                    }
                    let combined = texts.joined(separator: " | ")
                    if !combined.isEmpty { firstText = combined }
                }
            }
            return SwitcherStatus(footer: footer, noResults: nil, listChildCount: childCount, hasSelectableRow: hasRow, firstRowText: firstText)
        }

        // Footer hidden (renderNoResults / empty vault): inspect up to 6 children for message text.
        if childCount > 0 && childCount <= 6 {
            var slice: CFArray?
            if AXUIElementCopyAttributeValues(listEl, kAXChildrenAttribute as CFString, 0, childCount, &slice) == .success,
               let arr = slice as? [AXUIElement] {
                let s = arr.map { gatherStaticText($0, maxDepth: 3) }.filter { !$0.isEmpty }.joined(separator: " ")
                return SwitcherStatus(footer: "", noResults: s.isEmpty ? nil : s, listChildCount: childCount, hasSelectableRow: false, firstRowText: nil)
            }
        }
        return SwitcherStatus(footer: "", noResults: nil, listChildCount: childCount, hasSelectableRow: false, firstRowText: nil)
    }

    func postHotkey(holdMs: Int = 30) {
        let d = CGEvent(keyboardEventSource: source, virtualKey: hotkeyKeyCode, keyDown: true)!
        d.flags = hotkeyFlags
        d.post(tap: .cghidEventTap)
        if holdMs > 0 { sleepMs(holdMs) }
        let u = CGEvent(keyboardEventSource: source, virtualKey: hotkeyKeyCode, keyDown: false)!
        u.flags = hotkeyFlags
        u.post(tap: .cghidEventTap)
    }

    func postKey(_ code: CGKeyCode, _ flags: CGEventFlags = []) {
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)!
            e.flags = flags
            e.postToPid(pid)
        }
    }

    func postUnicode(_ text: String, delayUs: UInt32 = 0) {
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

    func dismiss(timeoutMs: Double = 3000) -> Bool {
        if !paneUp() { return true }
        postKey(53) // Esc
        let deadline = nowMs() + timeoutMs
        while nowMs() < deadline {
            if !paneUp() { return true }
            usleep(2_000)
        }
        // Fallback: Esc once more in case an overlay ate the first Esc.
        postKey(53)
        let deadline2 = nowMs() + timeoutMs
        while nowMs() < deadline2 {
            if !paneUp() { return true }
            usleep(2_000)
        }
        return !paneUp()
    }
}

/// Extracts the first integer (stripping commas) from a switcher footer string.
private func firstInteger(in text: String) -> Int? {
    let cleaned = text.replacingOccurrences(of: ",", with: "")
    var digits = ""
    for ch in cleaned {
        if ch.isNumber {
            digits.append(ch)
        } else if !digits.isEmpty {
            break
        }
    }
    return Int(digits)
}

// MARK: - Benchmark result schemas

private struct WarmSummonResult: Codable {
    var firstSummonWindowMs: Double
    var firstSummonCharMs: Double
    var trials: Int
    var windowP50Ms: Double
    var windowP95Ms: Double
    var windowMaxMs: Double
    var firstCharP50Ms: Double
    var firstCharP95Ms: Double
    var firstCharMaxMs: Double
    var observedCount: Int
    var diskVerifiedXDelta: Int
}

private struct PaintSample: Codable {
    var kind: String?
    var seq: Int
    var query: String
    var isOpen: Bool?
    var renderMs: Double
    var raf1Ms: Double
    var paintMs: Double
    var rows: Int
    var total: Int
}

private struct EditorKeySample: Codable {
    var kind: String
    var seq: Int
    var renderMs: Double
    var raf1Ms: Double
    var paintMs: Double
    var docLength: Int
}

private func readPaintSamples(from url: URL) -> [PaintSample] {
    guard let data = try? Data(contentsOf: url),
          let text = String(data: data, encoding: .utf8) else { return [] }
    let decoder = JSONDecoder()
    var out: [PaintSample] = []
    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
        if let sample = try? decoder.decode(PaintSample.self, from: Data(line.utf8)),
           sample.kind == nil || sample.kind == "switcher" {
            out.append(sample)
        }
    }
    return out
}

private func readEditorKeySamples(from url: URL) -> [EditorKeySample] {
    guard let data = try? Data(contentsOf: url),
          let text = String(data: data, encoding: .utf8) else { return [] }
    let decoder = JSONDecoder()
    var out: [EditorKeySample] = []
    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
        if let sample = try? decoder.decode(EditorKeySample.self, from: Data(line.utf8)),
           sample.kind == "editor_key" {
            out.append(sample)
        }
    }
    return out
}

private func measureIndexCacheBytes(in homeURL: URL) -> (sqliteBytes: Int64, totalBytes: Int64) {
    let dir = homeURL.appendingPathComponent("Library/Caches/Pane (Debug)", isDirectory: true)
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else {
        return (0, 0)
    }
    var sqliteBytes: Int64 = 0
    var totalBytes: Int64 = 0
    for name in names where name.hasPrefix("index-") {
        let p = dir.appendingPathComponent(name).path
        var st = stat()
        if lstat(p, &st) == 0 {
            totalBytes += st.st_size
            if name.hasSuffix(".sqlite") {
                sqliteBytes += st.st_size
            }
        }
    }
    return (sqliteBytes, totalBytes)
}

private struct SwitcherOpenResult: Codable {
    var trials: Int
    var renderP50Ms: Double
    var renderP95Ms: Double
    var renderMaxMs: Double
    var raf1P50Ms: Double
    var raf1P95Ms: Double
    var paintP50Ms: Double
    var paintP95Ms: Double
    var axP50Ms: Double
    var axP95Ms: Double
    var axMaxMs: Double
}

private struct SwitcherQueryResult: Codable {
    var name: String
    var transition: String
    var trials: Int
    var p50Ms: Double
    var p95Ms: Double
    var maxMs: Double
    var renderP50Ms: Double
    var renderP95Ms: Double
    var renderMaxMs: Double
    var raf1P50Ms: Double
    var raf1P95Ms: Double
    var axP50Ms: Double
    var axP95Ms: Double
    var axMaxMs: Double
}

private struct SwitcherBenchResult: Codable {
    var warmOpenMs: Double
    var open: SwitcherOpenResult
    var queries: [SwitcherQueryResult]
    var worstRenderP95Ms: Double
    var worstP95Ms: Double
    var worstAxP95Ms: Double
}

private struct ParkedRunResult: Codable {
    var kind: String
    var vault: String
    var notes: Int
    var freshSettleSeconds: Double
    var freshSettled: Bool
    var freshVmmapPaneFootprint: String?
    var freshMemory: MemorySnapshot
    var postSessionSettleSeconds: Double
    var vmmapPaneFootprint: String?
    var memory: MemorySnapshot
    var indexSqliteBytes: Int64
    var indexTotalBytes: Int64
    var indexAfterQuitBytes: Int64
    var warmSummon: WarmSummonResult?
    var switcher: SwitcherBenchResult?
}

private struct ColdRunSample: Codable {
    var pidReadyMs: Double
    var webReadyMs: Double
    var windowUpMs: Double
    var switcherUsableMs: Double
    var footer: String
}

private struct ColdSwitcherResult: Codable {
    var kind: String
    var vault: String
    var notes: Int
    var existingIndex: Bool
    var runs: [ColdRunSample]
    var medianUsableMs: Double
    var maxUsableMs: Double
}

private struct QuitAfterDeleteResult: Codable {
    var kind: String
    var vault: String
    var notes: Int
    var paneBeforeQuitMiB: Double
    var peakPaneMiB: Double
    var peakFourProcMiB: Double
    var quitMs: Double
    var canaryClearedAfterQuit: Bool
    var indexAfterQuitBytes: Int64
}

private struct OneMBAppResult: Codable {
    var kind: String
    var vault: String
    var noteBytes: Int
    var parkedMemory: MemorySnapshot
    var vmmapPaneFootprint: String?
    var summonWindowMs: Double
    var openMemory: MemorySnapshot
    var trials: Int
    var renderP50Ms: Double
    var renderP95Ms: Double
    var renderMaxMs: Double
    var raf1P50Ms: Double
    var raf1P95Ms: Double
    var paintP50Ms: Double
    var paintP95Ms: Double
    var keystrokeP50Ms: Double
    var keystrokeP95Ms: Double
    var keystrokeMaxMs: Double
    var diskVerifiedXDelta: Int
}

// MARK: - Benchmark routines

private func waitForSettle(pid: pid_t, minSeconds: Double, maxSeconds: Double) throws -> (settled: Bool, elapsed: Double, medianSnap: MemorySnapshot) {
    let start = nowMs()
    let minEnd = start + minSeconds * 1000.0
    let maxEnd = start + maxSeconds * 1000.0

    // Require 4 consecutive samples 4 s apart (12 s steady window) with ΔPane < 1 MiB and
    // ΔGPU < 2 MiB. WebKit holds GPU tile buffers for ~10 s after a note loads (LAB 2026-11-28),
    // so a shorter window can falsely settle on the post-load GPU plateau on large vaults.
    var window: [MemorySnapshot] = []
    var settled = false

    while nowMs() < maxEnd {
        if let snap = sampleMemory(rootPid: pid) {
            window.append(snap)
            if window.count > 4 { window.removeFirst() }
            if nowMs() >= minEnd, window.count == 4 {
                let paneMin = window.map(\.paneMiB).min() ?? 0
                let paneMax = window.map(\.paneMiB).max() ?? 0
                let gpuMin = window.map(\.gpuMiB).min() ?? 0
                let gpuMax = window.map(\.gpuMiB).max() ?? 0
                if (paneMax - paneMin) < 1.0 && (gpuMax - gpuMin) < 2.0 {
                    settled = true
                    break
                }
            }
        }
        sleep(4)
    }

    // Take 3 fresh samples 1s apart and return the middle sample by 4-process footprint.
    var finalSamples: [MemorySnapshot] = []
    for i in 0..<3 {
        if let s = sampleMemory(rootPid: pid) { finalSamples.append(s) }
        if i < 2 { sleep(1) }
    }
    guard !finalSamples.isEmpty else { throw BenchError(message: "process \(pid) disappeared during settle") }
    let sorted = finalSamples.sorted { $0.fourProcessMiB < $1.fourProcessMiB }
    return (settled, (nowMs() - start) / 1000.0, sorted[sorted.count / 2])
}

private func runWarmSummon(driver: PaneDriver, web: AXUIElement, trials: Int) throws -> WarmSummonResult {
    // Wait until a note is loaded in AXTextArea.
    var ta: AXUIElement?
    let dl = nowMs() + 15_000
    while nowMs() < dl {
        if let t = driver.textArea(in: web), (driver.charCount(t) ?? 0) > 0 {
            ta = t; break
        }
        usleep(10_000)
    }
    guard let ta else { throw BenchError(message: "editor AXTextArea never loaded for warm summon") }

    // Ensure parked first.
    _ = driver.dismiss()
    sleepMs(350)

    func oneTrial() throws -> (winMs: Double, charMs: Double, observed: Bool) {
        let beforeChars = driver.charCount(ta) ?? 0
        let t0 = nowMs()
        driver.postHotkey(holdMs: 30)
        var tWin = -1.0
        while nowMs() - t0 < 5_000 {
            if driver.paneUp() { tWin = nowMs() - t0; break }
            usleep(500)
        }
        guard tWin >= 0 else { throw BenchError(message: "pane did not summon within 5s") }
        driver.postKey(7) // 'x'
        var tChar = -1.0
        var obs = false
        while nowMs() - t0 < 5_000 {
            if (driver.charCount(ta) ?? 0) > beforeChars {
                tChar = nowMs() - t0
                obs = true
                break
            }
            usleep(500)
        }
        return (tWin, tChar, obs)
    }

    // First summon recorded separately (work Mac method: not part of warm distribution).
    let first = try oneTrial()
    guard first.observed else { throw BenchError(message: "first summon: 'x' was not observed in AX within 5s") }
    sleepMs(250)
    guard driver.dismiss() else { throw BenchError(message: "could not dismiss after first summon") }
    sleepMs(350)

    var wins: [Double] = []
    var chars: [Double] = []
    var observed = 1
    for trialIdx in 1...trials {
        let r = try oneTrial()
        guard r.observed else {
            throw BenchError(message: "warm summon trial \(trialIdx)/\(trials): first 'x' timed out after 5s")
        }
        wins.append(r.winMs)
        chars.append(r.charMs)
        observed += 1
        sleepMs(150)
        guard driver.dismiss() else { throw BenchError(message: "could not dismiss during warm summon loop") }
        // Past PaneController.toggle()'s 250 ms double-delivery guard.
        sleepMs(320)
    }

    // Pane is parked after the final dismiss; let both the disk flush and the FSEvents echo settle
    // before any follow-up switcher benchmark runs.
    sleepMs(1200)
    return WarmSummonResult(
        firstSummonWindowMs: first.winMs,
        firstSummonCharMs: first.charMs,
        trials: trials,
        windowP50Ms: median(wins),
        windowP95Ms: percentile(wins, 0.95),
        windowMaxMs: wins.max() ?? 0,
        firstCharP50Ms: median(chars),
        firstCharP95Ms: percentile(chars, 0.95),
        firstCharMaxMs: chars.max() ?? 0,
        observedCount: observed,
        diskVerifiedXDelta: -1
    )
}

private func runSwitcherBench(driver: PaneDriver, web: AXUIElement, paintLogURL: URL, notes: Int, maxTrials: Int) throws -> SwitcherBenchResult {
    // Summon pane if parked.
    if !driver.paneUp() {
        driver.postHotkey(holdMs: 30)
        let dl = nowMs() + 5_000
        while !driver.paneUp() && nowMs() < dl { usleep(1_000) }
        sleepMs(250)
    }

    func waitForOpenSample(afterSeq minSeq: Int, timeoutMs: Double = 10_000) throws -> PaintSample {
        let dl = nowMs() + timeoutMs
        while nowMs() < dl {
            let samples = readPaintSamples(from: paintLogURL)
            if let hit = samples.first(where: { $0.seq > minSeq && $0.isOpen == true }) {
                return hit
            }
            usleep(1_000)
        }
        let recent = readPaintSamples(from: paintLogURL).suffix(3).map { "\($0.seq):open=\($0.isOpen ?? false)" }.joined(separator: ",")
        throw BenchError(message: "timed out waiting for in-page ⌘P open sample after seq=\(minSeq) (recent=[\(recent)])")
    }

    func openSwitcherOnce() throws -> (sw: AXUIElement, axMs: Double, sample: PaintSample) {
        let minSeq = readPaintSamples(from: paintLogURL).last?.seq ?? 0
        let t0 = nowMs()
        driver.postKey(35, .maskCommand) // ⌘P
        var found: AXUIElement?
        let openDeadline = nowMs() + 90_000
        while nowMs() < openDeadline {
            if let s = driver.switcherDialog(in: web) {
                let st = driver.switcherStatus(s)
                if firstInteger(in: st.footer) == notes && !st.footer.contains("match") && st.hasSelectableRow {
                    found = s
                    break
                }
            }
            usleep(500)
        }
        let axMs = nowMs() - t0
        guard let found else { throw BenchError(message: "⌘P switcher did not render rows within 90s") }
        let sample = try waitForOpenSample(afterSeq: minSeq)
        return (found, axMs, sample)
    }

    func closeSwitcherAndWait() throws {
        driver.postKey(53) // Esc
        let dl = nowMs() + 5_000
        while nowMs() < dl {
            if driver.switcherDialog(in: web) == nil { return }
            usleep(1_000)
        }
        throw BenchError(message: "⌘P switcher did not close within 5s")
    }

    // First open (warmup + warmOpenMs).
    let firstOpen = try openSwitcherOnce()
    let warmOpenMs = firstOpen.axMs
    var sw = firstOpen.sw
    sleepMs(80)

    // Timed ⌘P opens (PLAN-0.8.0 §7: opening ⌘P is held to the same <= 16 ms p95 budget as a keystroke).
    var openRenderSamples: [Double] = []
    var openRaf1Samples: [Double] = []
    var openPaintSamples: [Double] = []
    var openAxSamples: [Double] = []
    for _ in 1...maxTrials {
        try closeSwitcherAndWait()
        sleepMs(60)
        let res = try openSwitcherOnce()
        sw = res.sw
        openRenderSamples.append(res.sample.renderMs)
        openRaf1Samples.append(res.sample.raf1Ms)
        openPaintSamples.append(res.sample.paintMs)
        openAxSamples.append(res.axMs)
        sleepMs(50)
    }
    let openResult = SwitcherOpenResult(
        trials: openRenderSamples.count,
        renderP50Ms: median(openRenderSamples),
        renderP95Ms: percentile(openRenderSamples, 0.95),
        renderMaxMs: openRenderSamples.max() ?? 0,
        raf1P50Ms: median(openRaf1Samples),
        raf1P95Ms: percentile(openRaf1Samples, 0.95),
        paintP50Ms: median(openPaintSamples),
        paintP95Ms: percentile(openPaintSamples, 0.95),
        axP50Ms: median(openAxSamples),
        axP95Ms: percentile(openAxSamples, 0.95),
        axMaxMs: openAxSamples.max() ?? 0
    )
    logErr("switcher open (\(openResult.trials) trials): render p50=\(String(format: "%.1f", openResult.renderP50Ms))ms p95=\(String(format: "%.1f", openResult.renderP95Ms))ms max=\(String(format: "%.1f", openResult.renderMaxMs))ms (2nd-rAF p50=\(String(format: "%.1f", openResult.paintP50Ms))ms p95=\(String(format: "%.1f", openResult.paintP95Ms))ms | ax p50=\(String(format: "%.1f", openResult.axP50Ms))ms p95=\(String(format: "%.1f", openResult.axP95Ms))ms)")
    sleepMs(100)

    func waitSwitcher(timeoutMs: Double = 120_000, predicate: (PaneDriver.SwitcherStatus) -> Bool) throws -> Double {
        let t0 = nowMs()
        let dl = t0 + timeoutMs
        while nowMs() < dl {
            let st = driver.switcherStatus(sw)
            if predicate(st) { return nowMs() - t0 }
            usleep(500)
        }
        let last = driver.switcherStatus(sw)
        throw BenchError(message: "switcher query timed out after \(Int(timeoutMs))ms; last state: footer='\(last.footer)' noResults='\(last.noResults ?? "")' rows=\(last.listChildCount) first='\(last.firstRowText ?? "")'")
    }

    guard let searchInput = driver.switcherSearchInput(sw) else {
        throw BenchError(message: "could not find switcher__search AXTextField")
    }

    func setSearchPrefix(_ prefix: String, settlePred: (PaneDriver.SwitcherStatus) -> Bool) throws {
        // Set prefix in a single AX value update (one `input` event, never touching clipboard
        // and never queuing N redundant scans while setting up an N-char prefix).
        if !driver.setSearchValue(searchInput, prefix) {
            driver.postKey(0, .maskCommand) // ⌘A fallback
            usleep(15_000)
            if prefix.isEmpty {
                driver.postKey(51)
            } else {
                driver.postUnicode(prefix, delayUs: 3_000)
            }
        }
        _ = try waitSwitcher(predicate: settlePred)
        // Ensure caret sits at the end of the search input before the timed single keystroke.
        driver.postKey(124, .maskCommand) // ⌘→
        sleepMs(50)
    }

    struct TransitionCase {
        let name: String
        let label: String
        let prefix: String
        let selectAllBeforeKey: Bool
        let useBackspace: Bool
        let key: String
        let targetQuery: String
        let prefixSettled: (PaneDriver.SwitcherStatus) -> Bool
        let targetSettled: (PaneDriver.SwitcherStatus) -> Bool
    }

    let c100 = notes / 100
    let c200 = notes / 200
    let cases: [TransitionCase] = [
        TransitionCase(
            name: "title_narrow",
            label: "zephyr + 'k' -> zephyrk (10->1)",
            prefix: "zephyr",
            selectAllBeforeKey: false,
            useBackspace: false,
            key: "k",
            targetQuery: "zephyrk",
            prefixSettled: { firstInteger(in: $0.footer) == 10 && $0.footer.contains("match") && $0.listChildCount > 0 },
            targetSettled: {
                firstInteger(in: $0.footer) == 1
                    && $0.footer.contains("match")
                    && ($0.firstRowText ?? "").contains("Zephyrk Log 15")
            }
        ),
        TransitionCase(
            name: "body_all",
            label: "sessionz + ⌫ -> session (0->\(notes))",
            prefix: "sessionz",
            selectAllBeforeKey: false,
            useBackspace: true,
            key: "",
            targetQuery: "session",
            prefixSettled: { ($0.noResults ?? "").contains("sessionz") },
            targetSettled: {
                firstInteger(in: $0.footer) == notes
                    && $0.footer.contains("match")
                    && $0.listChildCount > 0
            }
        ),
        TransitionCase(
            name: "body_ascii_hit",
            label: "quasarx + 'y' -> quasarxy (\(c100)->\(c200))",
            prefix: "quasarx",
            selectAllBeforeKey: false,
            useBackspace: false,
            key: "y",
            targetQuery: "quasarxy",
            prefixSettled: { firstInteger(in: $0.footer) == c100 && $0.footer.contains("match") && $0.listChildCount > 0 },
            targetSettled: {
                firstInteger(in: $0.footer) == c200
                    && $0.footer.contains("match")
                    && $0.listChildCount > 0
                    && ($0.firstRowText ?? "").contains("quasarxy")
            }
        ),
        TransitionCase(
            name: "body_miss",
            label: "absentxy + 'z' -> absentxyz (0->0)",
            prefix: "absentxy",
            selectAllBeforeKey: false,
            useBackspace: false,
            key: "z",
            targetQuery: "absentxyz",
            prefixSettled: { ($0.noResults ?? "").contains("absentxy") && !($0.noResults ?? "").contains("absentxyz") },
            targetSettled: { ($0.noResults ?? "").contains("absentxyz") }
        ),
        TransitionCase(
            name: "latin1_hit",
            label: "replace -> 'q' (0->\(c100))",
            prefix: "absentxy",
            selectAllBeforeKey: true,
            useBackspace: false,
            key: "q",
            targetQuery: "q",
            prefixSettled: { ($0.noResults ?? "").contains("absentxy") },
            targetSettled: {
                firstInteger(in: $0.footer) == c100
                    && $0.footer.contains("match")
                    && $0.listChildCount > 0
            }
        ),
        TransitionCase(
            name: "latin1_miss",
            label: "replace -> 'j' (0->0)",
            prefix: "absentxy",
            selectAllBeforeKey: true,
            useBackspace: false,
            key: "j",
            targetQuery: "j",
            prefixSettled: { ($0.noResults ?? "").contains("absentxy") },
            targetSettled: { ($0.noResults ?? "").contains("“j”") }
        ),
        TransitionCase(
            name: "latin2_hit",
            label: "quz + ⌫ -> qu (0->\(c100))",
            prefix: "quz",
            selectAllBeforeKey: false,
            useBackspace: true,
            key: "",
            targetQuery: "qu",
            prefixSettled: { ($0.noResults ?? "").contains("“quz”") },
            targetSettled: {
                firstInteger(in: $0.footer) == c100
                    && $0.footer.contains("match")
                    && $0.listChildCount > 0
            }
        ),
        TransitionCase(
            name: "latin2_miss",
            label: "j + 'q' -> jq (0->0)",
            prefix: "j",
            selectAllBeforeKey: false,
            useBackspace: false,
            key: "q",
            targetQuery: "jq",
            prefixSettled: { ($0.noResults ?? "").contains("“j”") },
            targetSettled: { ($0.noResults ?? "").contains("“jq”") }
        ),
        TransitionCase(
            name: "body_cjk1_hit",
            label: "replace -> '雪' (0->\(c100))",
            prefix: "absentxy",
            selectAllBeforeKey: true,
            useBackspace: false,
            key: "雪",
            targetQuery: "雪",
            prefixSettled: { ($0.noResults ?? "").contains("absentxy") },
            targetSettled: {
                firstInteger(in: $0.footer) == c100
                    && $0.footer.contains("match")
                    && $0.listChildCount > 0
                    && ($0.firstRowText ?? "").contains("雪")
            }
        ),
        TransitionCase(
            name: "body_cjk2_hit",
            label: "東 + '京' -> 東京 (\(c100)->\(c200))",
            prefix: "東",
            selectAllBeforeKey: false,
            useBackspace: false,
            key: "京",
            targetQuery: "東京",
            prefixSettled: { firstInteger(in: $0.footer) == c100 && $0.footer.contains("match") && $0.listChildCount > 0 },
            targetSettled: {
                firstInteger(in: $0.footer) == c200
                    && $0.footer.contains("match")
                    && $0.listChildCount > 0
                    && ($0.firstRowText ?? "").contains("東京")
            }
        ),
    ]

    func waitForPaintSample(afterSeq minSeq: Int, query: String, timeoutMs: Double = 5_000) throws -> PaintSample {
        let dl = nowMs() + timeoutMs
        while nowMs() < dl {
            let samples = readPaintSamples(from: paintLogURL)
            if let hit = samples.first(where: { $0.seq > minSeq && $0.isOpen != true && $0.query == query }) {
                return hit
            }
            usleep(1_000)
        }
        let recent = readPaintSamples(from: paintLogURL).suffix(3).map { "\($0.seq):'\($0.query)'" }.joined(separator: ",")
        throw BenchError(message: "timed out waiting for in-page paint sample query='\(query)' after seq=\(minSeq) (recent=[\(recent)])")
    }

    var results: [SwitcherQueryResult] = []
    for tc in cases {
        let targetQuery = tc.targetQuery
        var paintSamples: [Double] = []
        var renderSamples: [Double] = []
        var raf1Samples: [Double] = []
        var axSamples: [Double] = []
        for trialIdx in 1...maxTrials {
            if tc.prefixSettled(driver.switcherStatus(sw)) {
                try setSearchPrefix("absentreset", settlePred: { ($0.noResults ?? "").contains("absentreset") })
            }
            try setSearchPrefix(tc.prefix, settlePred: tc.prefixSettled)
            if tc.selectAllBeforeKey {
                let wantLen = tc.prefix.utf16.count
                var range = CFRange(location: 0, length: wantLen)
                if let axRange = AXValueCreate(.cfRange, &range) {
                    _ = AXUIElementSetAttributeValue(searchInput, kAXSelectedTextRangeAttribute as CFString, axRange)
                }
                let selDeadline = nowMs() + 500
                var selected = false
                while nowMs() < selDeadline {
                    if let v = driver.attr(searchInput, kAXSelectedTextRangeAttribute) {
                        var cur = CFRange()
                        if AXValueGetValue(v as! AXValue, .cfRange, &cur), cur.length == wantLen {
                            selected = true
                            break
                        }
                    }
                    driver.postKey(0, .maskCommand) // ⌘A fallback
                    sleepMs(30)
                }
                guard selected else { throw BenchError(message: "could not select prefix '\(tc.prefix)' before replacement keystroke") }
            }
            let minSeq = readPaintSamples(from: paintLogURL).last?.seq ?? 0
            let t0 = nowMs()
            if tc.useBackspace {
                driver.postKey(51) // Backspace
            } else {
                driver.postUnicode(tc.key)
            }
            _ = try waitSwitcher(predicate: tc.targetSettled)
            let axDt = nowMs() - t0
            let paint = try waitForPaintSample(afterSeq: minSeq, query: targetQuery)
            paintSamples.append(paint.paintMs)
            renderSamples.append(paint.renderMs)
            raf1Samples.append(paint.raf1Ms)
            axSamples.append(axDt)
            if trialIdx % 5 == 0 && trialIdx < maxTrials && paint.paintMs > 1000.0 {
                logErr("switcher \(tc.name) progress: \(trialIdx)/\(maxTrials) (render=\(String(format: "%.0f", paint.renderMs))ms paint=\(String(format: "%.0f", paint.paintMs))ms ax=\(String(format: "%.0f", axDt))ms)")
            }
        }
        results.append(SwitcherQueryResult(
            name: tc.name,
            transition: tc.label,
            trials: paintSamples.count,
            p50Ms: median(paintSamples),
            p95Ms: percentile(paintSamples, 0.95),
            maxMs: paintSamples.max() ?? 0,
            renderP50Ms: median(renderSamples),
            renderP95Ms: percentile(renderSamples, 0.95),
            renderMaxMs: renderSamples.max() ?? 0,
            raf1P50Ms: median(raf1Samples),
            raf1P95Ms: percentile(raf1Samples, 0.95),
            axP50Ms: median(axSamples),
            axP95Ms: percentile(axSamples, 0.95),
            axMaxMs: axSamples.max() ?? 0
        ))
        logErr("switcher \(tc.name) (\(paintSamples.count) trials): render p50=\(String(format: "%.1f", median(renderSamples)))ms p95=\(String(format: "%.1f", percentile(renderSamples, 0.95)))ms (2nd-rAF p50=\(String(format: "%.1f", median(paintSamples)))ms p95=\(String(format: "%.1f", percentile(paintSamples, 0.95)))ms | ax p50=\(String(format: "%.1f", median(axSamples)))ms p95=\(String(format: "%.1f", percentile(axSamples, 0.95)))ms)")
    }

    // Close switcher and dismiss.
    driver.postKey(53)
    sleepMs(100)
    _ = driver.dismiss()

    let worstRenderP95 = results.map(\.renderP95Ms).max() ?? 0
    let worstP95 = results.map(\.p95Ms).max() ?? 0
    let worstAxP95 = results.map(\.axP95Ms).max() ?? 0
    return SwitcherBenchResult(
        warmOpenMs: warmOpenMs,
        open: openResult,
        queries: results,
        worstRenderP95Ms: worstRenderP95,
        worstP95Ms: worstP95,
        worstAxP95Ms: worstAxP95
    )
}

/// Scripted everyday session (PLAN-0.8.0.md section 7 item 3): summon, type into the open note,
/// open ⌘P with a query, close ⌘P, dismiss, then settle parked for `postSettleS` (60 s).
/// Typed text intentionally contains no `'x'` characters so a follow-up warm-summon disk check
/// (`countAddedXOnDisk`) remains exact.
private func runScriptedSession(driver: PaneDriver, web: AXUIElement) throws {
    if !driver.paneUp() {
        driver.postHotkey(holdMs: 30)
        let dl = nowMs() + 10_000
        while !driver.paneUp() && nowMs() < dl { usleep(1_000) }
        guard driver.paneUp() else { throw BenchError(message: "scripted session: pane did not summon") }
        sleepMs(250)
    }

    var ta: AXUIElement?
    let tdl = nowMs() + 30_000
    while nowMs() < tdl {
        let activeWeb = driver.webArea() ?? web
        if let t = driver.textArea(in: activeWeb), (driver.charCount(t) ?? 0) > 0 {
            ta = t; break
        }
        usleep(10_000)
    }
    guard let ta else { throw BenchError(message: "scripted session: editor text area did not load") }

    let beforeChars = driver.charCount(ta) ?? 0
    // Post >=55 ms apart (LAB.md / t1.swift: faster synthetic bursts drop characters in CodeMirror).
    // Phrase deliberately contains zero 'x' characters so warm-summon disk delta remains exact.
    let phrase = "benchrun"
    driver.postUnicode(phrase, delayUs: 55_000)
    let typeDl = nowMs() + 10_000
    while (driver.charCount(ta) ?? 0) < beforeChars + phrase.count && nowMs() < typeDl {
        usleep(2_000)
    }
    guard (driver.charCount(ta) ?? 0) >= beforeChars + phrase.count else {
        throw BenchError(message: "scripted session: typed phrase did not land in editor AX (before=\(beforeChars) after=\(driver.charCount(ta) ?? -1))")
    }
    sleepMs(200)

    // Open ⌘P, wait for selectable rows, run a query ("zephyrk" -> 1 match across all vault sizes).
    driver.postKey(35, .maskCommand) // ⌘P
    var sw: AXUIElement?
    let openDl = nowMs() + 120_000
    while nowMs() < openDl {
        let activeWeb = driver.webArea() ?? web
        if let s = driver.switcherDialog(in: activeWeb) {
            let st = driver.switcherStatus(s)
            if !st.footer.isEmpty && st.hasSelectableRow {
                sw = s; break
            }
        }
        usleep(2_000)
    }
    guard let sw, let searchInput = driver.switcherSearchInput(sw) else {
        throw BenchError(message: "scripted session: ⌘P switcher did not open")
    }

    _ = driver.setSearchValue(searchInput, "zephyrk")
    let qDl = nowMs() + 120_000
    var qDone = false
    while nowMs() < qDl {
        let st = driver.switcherStatus(sw)
        if firstInteger(in: st.footer) == 1
            && st.footer.contains("match")
            && (st.firstRowText ?? "").contains("Zephyrk Log 15") {
            qDone = true; break
        }
        usleep(2_000)
    }
    guard qDone else { throw BenchError(message: "scripted session: ⌘P query 'zephyrk' timed out") }
    sleepMs(150)

    // Close ⌘P, then dismiss the pane and verify it parked.
    driver.postKey(53) // Esc closes ⌘P
    sleepMs(200)
    guard driver.dismiss() else { throw BenchError(message: "scripted session: pane did not dismiss") }
}

private func cmdParked(
    appURL: URL,
    vaultURL: URL,
    settleMinS: Double,
    settleMaxS: Double,
    postSettleS: Double,
    withWarmSummon: Bool,
    summonTrials: Int,
    withSwitcher: Bool,
    switcherTrials: Int
) throws {
    assertScratchApp(appURL)
    assertSafeVault(vaultURL)
    let manifestURL = vaultURL.appendingPathComponent(".bench-manifest.json")
    guard let d = try? Data(contentsOf: manifestURL),
          let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let notes = j["notes"] as? Int else {
        throw BenchError(message: "missing .bench-manifest.json in \(vaultURL.path)")
    }

    let backup = try NoteBackup.captureNewest(in: vaultURL)
    let pane = try IsolatedPane(sourceApp: appURL, vault: vaultURL, tag: "parked-\(notes)")
    cleanupCoordinator.register(pane: pane, vault: vaultURL, backup: backup)
    defer { cleanupCoordinator.cleanupBestEffort() }
    _ = try pane.launch()

    // 1. Fresh parked memory (before first summon).
    logErr("fresh parked v\(notes) (pid \(pane.pid)): settling (\(Int(settleMinS))–\(Int(settleMaxS))s)...")
    let freshSettle = try waitForSettle(pid: pane.pid, minSeconds: settleMinS, maxSeconds: settleMaxS)
    let freshVmmap = vmmapFootprintString(pid: pane.pid)
    logErr(String(format: "fresh parked v%d settled=%@ (%.1fs): Pane=%.2f 4-proc=%.2f coalition=%.2f MiB (vmmap=%@)",
                  notes, "\(freshSettle.settled)", freshSettle.elapsed, freshSettle.medianSnap.paneMiB,
                  freshSettle.medianSnap.fourProcessMiB, freshSettle.medianSnap.coalitionMiB, freshVmmap ?? "n/a"))

    // 2. Scripted session (summon, type, ⌘P query, dismiss) + 60 s at-rest settle (section 7 item 3).
    let driver = PaneDriver(pane: pane)
    guard let web = driver.waitForWebArea(timeoutMs: 30_000) else {
        throw BenchError(message: "AXWebArea did not become ready")
    }
    logErr("running scripted session on v\(notes) (summon, type, ⌘P query, dismiss)...")
    try runScriptedSession(driver: driver, web: web)

    logErr("waiting \(Int(postSettleS))s parked after scripted session on v\(notes)...")
    let postStart = nowMs()
    sleep(UInt32(max(1, Int(postSettleS))))
    var postSamples: [MemorySnapshot] = []
    for i in 0..<3 {
        if let s = sampleMemory(rootPid: pane.pid) { postSamples.append(s) }
        if i < 2 { sleep(1) }
    }
    guard !postSamples.isEmpty else { throw BenchError(message: "process \(pane.pid) disappeared during post-session settle") }
    let atRestSnap = postSamples.sorted { $0.fourProcessMiB < $1.fourProcessMiB }[postSamples.count / 2]
    let atRestVmmap = vmmapFootprintString(pid: pane.pid)
    let postElapsed = (nowMs() - postStart) / 1000.0
    logErr(String(format: "at-rest v%d (after session + %.0fs): Pane=%.2f 4-proc=%.2f coalition=%.2f MiB (vmmap=%@)",
                  notes, postElapsed, atRestSnap.paneMiB,
                  atRestSnap.fourProcessMiB, atRestSnap.coalitionMiB, atRestVmmap ?? "n/a"))

    var warmResult: WarmSummonResult? = nil
    var switcherResult: SwitcherBenchResult? = nil

    if withWarmSummon {
        logErr("running warm summon on v\(notes) (\(summonTrials) trials)...")
        warmResult = try runWarmSummon(driver: driver, web: web, trials: summonTrials)
    }
    if withSwitcher {
        logErr("running ⌘P keystroke bench on v\(notes) (\(switcherTrials) samples/query)...")
        switcherResult = try runSwitcherBench(driver: driver, web: web, paintLogURL: pane.paintLogURL, notes: notes, maxTrials: switcherTrials)
    }

    let indexAtRest = measureIndexCacheBytes(in: pane.homeURL)
    pane.terminateProcessOnly()
    let indexAfterQuit = measureIndexCacheBytes(in: pane.homeURL).totalBytes

    try cleanupCoordinator.finishAndRestore {
        if var w = warmResult {
            w.diskVerifiedXDelta = backup.countAddedXOnDisk()
            warmResult = w
        }
    }

    emitJSON(ParkedRunResult(
        kind: "app_parked",
        vault: vaultURL.lastPathComponent,
        notes: notes,
        freshSettleSeconds: freshSettle.elapsed,
        freshSettled: freshSettle.settled,
        freshVmmapPaneFootprint: freshVmmap,
        freshMemory: freshSettle.medianSnap,
        postSessionSettleSeconds: postElapsed,
        vmmapPaneFootprint: atRestVmmap,
        memory: atRestSnap,
        indexSqliteBytes: indexAtRest.sqliteBytes,
        indexTotalBytes: indexAtRest.totalBytes,
        indexAfterQuitBytes: indexAfterQuit,
        warmSummon: warmResult,
        switcher: switcherResult
    ))
}

private func sqliteIndexedCount(at dbURL: URL, immutable: Bool = false) -> Int {
    var db: OpaquePointer?
    let path: String
    let flags: Int32
    if immutable {
        path = "file:" + dbURL.path + "?immutable=1"
        flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI
    } else {
        path = dbURL.path
        flags = SQLITE_OPEN_READONLY
    }
    guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
        if let db { sqlite3_close_v2(db) }
        return -1
    }
    defer { sqlite3_close_v2(db) }
    var stmt: OpaquePointer?
    var count = -1
    if sqlite3_prepare_v2(db, "SELECT count(*) FROM notes WHERE indexed = 1", -1, &stmt, nil) == SQLITE_OK,
       let stmt {
        if sqlite3_step(stmt) == SQLITE_ROW {
            count = Int(sqlite3_column_int(stmt, 0))
        }
        sqlite3_finalize(stmt)
    }
    return count
}

private func walFileSize(for dbURL: URL) -> Int64 {
    var st = stat()
    if lstat(dbURL.path + "-wal", &st) == 0 {
        return st.st_size
    }
    return 0
}

private func waitForFullSQLiteIndex(
    in homeURL: URL,
    expectedIndexed: Int,
    waitForWalTruncate: Bool = false,
    timeoutS: Double = 180.0
) throws -> URL {
    let caches = homeURL.appendingPathComponent("Library/Caches/Pane (Debug)")
    let deadline = nowMs() + timeoutS * 1000.0
    var reachedFullAt: Double? = nil
    while nowMs() < deadline {
        if let names = try? FileManager.default.contentsOfDirectory(atPath: caches.path),
           let sqliteName = names.first(where: { $0.hasPrefix("index-") && $0.hasSuffix(".sqlite") }) {
            let dbURL = caches.appendingPathComponent(sqliteName)
            let count = sqliteIndexedCount(at: dbURL)
            if count >= expectedIndexed {
                if !waitForWalTruncate {
                    return dbURL
                }
                if reachedFullAt == nil {
                    reachedFullAt = nowMs()
                }
                // After a bulk build (>= 200 writes), stepReconcile runs optimizeFTS + WAL truncate;
                // wait until -wal is truncated to 0 bytes (or 5 s after reaching full count if
                // writes < 200 and no optimize/truncate runs until close).
                if walFileSize(for: dbURL) == 0 || (nowMs() - (reachedFullAt ?? nowMs())) > 5_000 {
                    return dbURL
                }
            }
        }
        usleep(100_000)
    }
    throw BenchError(message: "timed out waiting for SQLite index to reach \(expectedIndexed) indexed notes in \(caches.path)")
}

private func cmdColdSwitcher(appURL: URL, vaultURL: URL, runs: Int, existingIndex: Bool) throws {
    assertScratchApp(appURL)
    assertSafeVault(vaultURL)
    let manifestURL = vaultURL.appendingPathComponent(".bench-manifest.json")
    guard let d = try? Data(contentsOf: manifestURL),
          let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let notes = j["notes"] as? Int else {
        throw BenchError(message: "missing .bench-manifest.json in \(vaultURL.path)")
    }

    // When measuring ordinary launch with an existing index, build one clean finalized SQLite cache
    // first, then copy it into each fresh IsolatedPane before launching.
    var seedDir: URL? = nil
    var seedSqliteName: String? = nil
    defer {
        if let seedDir { try? FileManager.default.removeItem(at: seedDir) }
    }
    if existingIndex {
        logErr("pre-warming existing SQLite index on v\(notes)...")
        let warm = try IsolatedPane(sourceApp: appURL, vault: vaultURL, tag: "seed-\(notes)")
        cleanupCoordinator.register(pane: warm)
        _ = try warm.launch()
        let dbURL = try waitForFullSQLiteIndex(
            in: warm.homeURL,
            expectedIndexed: notes,
            waitForWalTruncate: true,
            timeoutS: 180.0
        )
        warm.terminateProcessOnly()
        let sDir = URL(fileURLWithPath: "/tmp/pane-bench-seed-\(getpid())-\(notes)-\(UInt32.random(in: 1000...9999))")
        try FileManager.default.createDirectory(at: sDir, withIntermediateDirectories: true)
        let seedFile = sDir.appendingPathComponent(dbURL.lastPathComponent)
        try FileManager.default.copyItem(at: dbURL, to: seedFile)
        let verifiedCount = sqliteIndexedCount(at: seedFile, immutable: true)
        guard verifiedCount == notes else {
            throw BenchError(message: "pre-warmed seed SQLite has \(verifiedCount)/\(notes) indexed rows after clean quit")
        }
        var st = stat()
        let seedMiB = lstat(seedFile.path, &st) == 0 ? Double(st.st_size) / (1024.0 * 1024.0) : 0
        logErr(String(format: "pre-warmed seed SQLite verified: %d/%d indexed (%.1f MiB)", verifiedCount, notes, seedMiB))
        seedDir = sDir
        seedSqliteName = dbURL.lastPathComponent
        try cleanupCoordinator.finishAndRestore()
        sleepMs(300)
    }

    let modeLabel = existingIndex ? "existing-index" : "no-index"
    var samples: [ColdRunSample] = []
    for r in 1...runs {
        let pane = try IsolatedPane(sourceApp: appURL, vault: vaultURL, tag: "cold-\(existingIndex ? "warm" : "new")-\(notes)-r\(r)")
        cleanupCoordinator.register(pane: pane)
        defer { cleanupCoordinator.cleanupBestEffort() }

        if existingIndex, let seedDir, let seedSqliteName {
            let cachesDir = pane.homeURL.appendingPathComponent("Library/Caches/Pane (Debug)")
            try FileManager.default.createDirectory(at: cachesDir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(
                at: seedDir.appendingPathComponent(seedSqliteName),
                to: cachesDir.appendingPathComponent(seedSqliteName)
            )
        }

        let (launchStart, pidReady) = try pane.launch()

        let driver = PaneDriver(pane: pane)
        guard let web = driver.waitForWebArea(timeoutMs: 60_000) else {
            throw BenchError(message: "cold launch (\(modeLabel)): AXWebArea did not appear")
        }
        let webReady = nowMs() - launchStart

        // Summon and immediately ask for ⌘P.
        var winUp = -1.0
        let sumDeadline = nowMs() + 15_000
        while nowMs() < sumDeadline {
            driver.postHotkey(holdMs: 30)
            let wdl = nowMs() + 1_500
            while nowMs() < wdl {
                if driver.paneUp() { winUp = nowMs() - launchStart; break }
                usleep(1_000)
            }
            if winUp >= 0 { break }
            sleepMs(100)
        }
        guard winUp >= 0 else {
            throw BenchError(message: "cold launch (\(modeLabel)): pane did not summon")
        }

        // Give focus a beat to settle after the window appears, then send ⌘P once per launch
        // (never toggle ⌘P a second time in the same launch, which could close a slow switcher).
        sleepMs(40)
        driver.postKey(35, .maskCommand)
        var usableMs = -1.0
        var footerText = ""
        let swDeadline = nowMs() + 120_000
        while nowMs() < swDeadline {
            let activeWeb = driver.webArea() ?? web
            if let sw = driver.switcherDialog(in: activeWeb) {
                let st = driver.switcherStatus(sw)
                // Require both a rendered footer AND at least one selectable `.switcher__row` option
                // so D5's indexing-progress footer alone never counts as a usable ⌘P.
                if !st.footer.isEmpty && st.hasSelectableRow {
                    usableMs = nowMs() - launchStart
                    footerText = st.footer
                    break
                }
            }
            usleep(2_000)
        }
        try cleanupCoordinator.finishAndRestore()
        guard usableMs >= 0 else { throw BenchError(message: "cold launch (\(modeLabel)): ⌘P never became usable within 120s") }

        samples.append(ColdRunSample(
            pidReadyMs: pidReady,
            webReadyMs: webReady,
            windowUpMs: winUp,
            switcherUsableMs: usableMs,
            footer: footerText
        ))
        logErr(String(format: "cold launch (%@) v%d run %d/%d: usable ⌘P in %.0f ms (pid=%.0f web=%.0f win=%.0f | %@)",
                      modeLabel, notes, r, runs, usableMs, pidReady, webReady, winUp, footerText))
        sleepMs(500)
    }

    emitJSON(ColdSwitcherResult(
        kind: existingIndex ? "app_cold_existing" : "app_cold_switcher",
        vault: vaultURL.lastPathComponent,
        notes: notes,
        existingIndex: existingIndex,
        runs: samples,
        medianUsableMs: median(samples.map(\.switcherUsableMs)),
        maxUsableMs: samples.map(\.switcherUsableMs).max() ?? 0
    ))
}

private func cmdQuitAfterDelete(appURL: URL, vaultURL: URL) throws {
    assertScratchApp(appURL)
    assertSafeVault(vaultURL)
    let manifestURL = vaultURL.appendingPathComponent(".bench-manifest.json")
    guard let d = try? Data(contentsOf: manifestURL),
          let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let notes = j["notes"] as? Int else {
        throw BenchError(message: "missing .bench-manifest.json in \(vaultURL.path)")
    }

    // Inject one newest canary note inside the scratch bench vault (never mutating existing notes)
    // so Pane opens it automatically on summon and ⌃X deletes it through the full UI + SQLite path.
    let canaryName = "2029-12-31-2359-bench-del-canary.md"
    let canaryToken = "BENCH_QUIT_DEL_CANARY_887766"
    let canaryURL = vaultURL.appendingPathComponent(canaryName)
    let canaryText = "# Bench Delete Canary\n\n\(canaryToken) paragraph text to verify delete-time removal.\n"
    try Data(canaryText.utf8).write(to: canaryURL, options: .atomic)
    defer { try? FileManager.default.removeItem(at: canaryURL) }

    let pane = try IsolatedPane(sourceApp: appURL, vault: vaultURL, tag: "quitdel-\(notes)")
    cleanupCoordinator.register(pane: pane)
    defer { cleanupCoordinator.cleanupBestEffort() }
    _ = try pane.launch()

    logErr("quit-after-delete v\(notes): waiting for full SQLite index (\(notes + 1) notes)...")
    let dbURL = try waitForFullSQLiteIndex(
        in: pane.homeURL,
        expectedIndexed: notes + 1,
        waitForWalTruncate: true,
        timeoutS: 180.0
    )
    sleepMs(200)

    let driver = PaneDriver(pane: pane)
    guard let web = driver.waitForWebArea(timeoutMs: 30_000) else {
        throw BenchError(message: "quit-after-delete: AXWebArea did not become ready")
    }

    // Summon pane -> newest note (our canary) loads -> press ⌃X to delete it.
    driver.postHotkey(holdMs: 30)
    let sumDl = nowMs() + 10_000
    while !driver.paneUp() && nowMs() < sumDl { usleep(1_000) }
    guard driver.paneUp() else { throw BenchError(message: "quit-after-delete: pane did not summon") }

    let taDl = nowMs() + 15_000
    var loaded = false
    while nowMs() < taDl {
        if let ta = driver.textArea(in: driver.webArea() ?? web),
           let val = driver.attr(ta, kAXValueAttribute) as? String,
           val.contains(canaryToken) {
            loaded = true
            break
        }
        usleep(10_000)
    }
    guard loaded else { throw BenchError(message: "quit-after-delete: canary note did not load in editor") }
    sleepMs(200)

    // Delete via ⌃X (virtual key 7 = 'x' + Control).
    driver.postKey(7, .maskControl)
    let delDl = nowMs() + 10_000
    while FileManager.default.fileExists(atPath: canaryURL.path) && nowMs() < delDl {
        usleep(10_000)
    }
    guard !FileManager.default.fileExists(atPath: canaryURL.path) else {
        throw BenchError(message: "quit-after-delete: ⌃X did not delete canary note from vault")
    }
    // Wait briefly for Layer 1 `SQLiteNoteIndex.forget` + WAL truncate to finish on `indexQueue`.
    sleepMs(600)

    let beforeSnap = sampleMemory(rootPid: pane.pid)
    let paneBefore = beforeSnap?.paneMiB ?? 0
    var peakPane = paneBefore
    var peakFour = beforeSnap?.fourProcessMiB ?? 0

    let targetPid = pane.pid
    guard let running = NSRunningApplication(processIdentifier: targetPid) else {
        throw BenchError(message: "quit-after-delete: Pane pid \(targetPid) not found")
    }
    let q0 = nowMs()
    running.terminate()
    let qDl = q0 + 10_000
    while isProcessAlive(targetPid) && nowMs() < qDl {
        if let s = sampleMemory(rootPid: targetPid) {
            peakPane = max(peakPane, s.paneMiB)
            peakFour = max(peakFour, s.fourProcessMiB)
        }
        usleep(2_000)
    }
    let quitMs = nowMs() - q0
    guard !isProcessAlive(targetPid) else {
        throw BenchError(message: "quit-after-delete: Pane did not terminate within 10s")
    }

    // Verify deleted canary text is absent from `.sqlite`, `-wal`, `-shm` after quit.
    let needle = Data(canaryToken.utf8)
    var foundCanary = false
    for suffix in ["", "-wal", "-shm"] {
        if let data = try? Data(contentsOf: URL(fileURLWithPath: dbURL.path + suffix)),
           data.range(of: needle) != nil {
            foundCanary = true
        }
    }
    let afterQuitBytes = measureIndexCacheBytes(in: pane.homeURL).totalBytes
    try cleanupCoordinator.finishAndRestore()

    logErr(String(format: "quit-after-delete v%d: quit=%.1f ms | Pane %.1f -> peak %.1f MiB (4-proc peak %.1f MiB) | canaryCleared=%@",
                  notes, quitMs, paneBefore, peakPane, peakFour, "\(!foundCanary)"))

    emitJSON(QuitAfterDeleteResult(
        kind: "app_quit_after_delete",
        vault: vaultURL.lastPathComponent,
        notes: notes,
        paneBeforeQuitMiB: paneBefore,
        peakPaneMiB: peakPane,
        peakFourProcMiB: peakFour,
        quitMs: quitMs,
        canaryClearedAfterQuit: !foundCanary,
        indexAfterQuitBytes: afterQuitBytes
    ))
}

private func cmdOneMB(appURL: URL, vaultURL: URL, trials: Int) throws {
    assertScratchApp(appURL)
    assertSafeVault(vaultURL)
    let backup = try NoteBackup.captureNewest(in: vaultURL)
    let pane = try IsolatedPane(sourceApp: appURL, vault: vaultURL, tag: "onemb")
    cleanupCoordinator.register(pane: pane, vault: vaultURL, backup: backup)
    defer { cleanupCoordinator.cleanupBestEffort() }
    _ = try pane.launch()

    logErr("1 MiB vault (pid \(pane.pid)): settling parked memory...")
    let settle = try waitForSettle(pid: pane.pid, minSeconds: 12, maxSeconds: 40)
    let vmmapStr = vmmapFootprintString(pid: pane.pid)

    let driver = PaneDriver(pane: pane)
    guard let web = driver.waitForWebArea(timeoutMs: 30_000) else {
        throw BenchError(message: "1 MiB: AXWebArea not ready")
    }

    let st0 = nowMs()
    driver.postHotkey(holdMs: 30)
    while !driver.paneUp() && nowMs() - st0 < 10_000 { usleep(1_000) }
    let summonWinMs = nowMs() - st0
    sleepMs(400)

    var ta: AXUIElement?
    let tdl = nowMs() + 15_000
    while nowMs() < tdl {
        if let t = driver.textArea(in: web),
           let visible = driver.attr(t, kAXValueAttribute) as? String,
           visible.contains("One Megabyte Stress Note") {
            ta = t; break
        }
        usleep(10_000)
    }
    guard let ta else {
        throw BenchError(message: "1 MiB: editor text area did not load 1 MiB note")
    }

    let openMem = sampleMemory(rootPid: pane.pid) ?? settle.medianSnap

    func waitForEditorKeySample(afterSeq minSeq: Int, timeoutMs: Double = 5_000) throws -> EditorKeySample {
        let dl = nowMs() + timeoutMs
        while nowMs() < dl {
            let samples = readEditorKeySamples(from: pane.paintLogURL)
            if let hit = samples.first(where: { $0.seq > minSeq }) {
                return hit
            }
            usleep(1_000)
        }
        throw BenchError(message: "1 MiB: timed out waiting for in-page editor_key sample after seq=\(minSeq)")
    }

    // Warmup one character, then time `trials` individual keystrokes using both in-page timer and AX proxy.
    var keyTimes: [Double] = []
    var renderTimes: [Double] = []
    var raf1Times: [Double] = []
    var paintTimes: [Double] = []
    for idx in 0..<(trials + 1) {
        let minSeq = readEditorKeySamples(from: pane.paintLogURL).last?.seq ?? 0
        let before = driver.charCount(ta) ?? 0
        let kt0 = nowMs()
        driver.postKey(7) // 'x'
        var observed = false
        var axDt = 0.0
        while nowMs() - kt0 < 5_000 {
            if (driver.charCount(ta) ?? 0) > before {
                axDt = nowMs() - kt0
                observed = true
                break
            }
            usleep(500)
        }
        guard observed else {
            throw BenchError(message: "1 MiB keystroke \(idx) was not observed in AX within 5s")
        }
        let sample = try waitForEditorKeySample(afterSeq: minSeq)
        if idx > 0 {
            keyTimes.append(axDt)
            renderTimes.append(sample.renderMs)
            raf1Times.append(sample.raf1Ms)
            paintTimes.append(sample.paintMs)
        }
        sleepMs(150)
    }

    // Dismiss to flush to disk, wait briefly, then terminate and verify on disk.
    _ = driver.dismiss()
    sleepMs(700)
    var diskDelta = -1
    try cleanupCoordinator.finishAndRestore {
        diskDelta = backup.countAddedXOnDisk()
    }

    emitJSON(OneMBAppResult(
        kind: "app_one_mb",
        vault: vaultURL.lastPathComponent,
        noteBytes: backup.data.count,
        parkedMemory: settle.medianSnap,
        vmmapPaneFootprint: vmmapStr,
        summonWindowMs: summonWinMs,
        openMemory: openMem,
        trials: keyTimes.count,
        renderP50Ms: median(renderTimes),
        renderP95Ms: percentile(renderTimes, 0.95),
        renderMaxMs: renderTimes.max() ?? 0,
        raf1P50Ms: median(raf1Times),
        raf1P95Ms: percentile(raf1Times, 0.95),
        paintP50Ms: median(paintTimes),
        paintP95Ms: percentile(paintTimes, 0.95),
        keystrokeP50Ms: median(keyTimes),
        keystrokeP95Ms: percentile(keyTimes, 0.95),
        keystrokeMaxMs: keyTimes.max() ?? 0,
        diskVerifiedXDelta: diskDelta
    ))
}

// MARK: - CLI entry point

@main
@MainActor
struct AppBenchMain {
    static func main() {
        installSignalCleanup()
        let args = Array(CommandLine.arguments.dropFirst())
        guard let cmd = args.first else {
            fail("usage: app-bench <env|parked|cold-switcher|one-mb> [options]")
        }
        if cmd == "env" {
            emitJSON(collectHostEnv())
            return
        }

        guard AXIsProcessTrusted() else {
            fail("this terminal is not trusted for Accessibility (AXIsProcessTrusted() == false)")
        }

        var appPath = ""
        var vaultPath = ""
        var settleMinS = 12.0
        var settleMaxS = 90.0
        var postSettleS = 60.0
        var withWarmSummon = false
        var summonTrials = 20
        var withSwitcher = false
        var switcherTrials = 20
        var runs = 3
        var trials = 20
        var existingIndex = false

        var i = 1
        while i < args.count {
            switch args[i] {
            case "--app": i += 1; appPath = args[i]
            case "--vault": i += 1; vaultPath = args[i]
            case "--settle-min-s": i += 1; settleMinS = Double(args[i]) ?? 12.0
            case "--settle-max-s": i += 1; settleMaxS = Double(args[i]) ?? 90.0
            case "--post-settle-s": i += 1; postSettleS = Double(args[i]) ?? 60.0
            case "--with-warm-summon": withWarmSummon = true
            case "--summon-trials": i += 1; summonTrials = Int(args[i]) ?? 20
            case "--with-switcher": withSwitcher = true
            case "--switcher-trials": i += 1; switcherTrials = Int(args[i]) ?? 20
            case "--runs": i += 1; runs = Int(args[i]) ?? 3
            case "--trials": i += 1; trials = Int(args[i]) ?? 20
            case "--existing-index": existingIndex = true
            default: fail("unknown option: \(args[i])")
            }
            i += 1
        }

        guard !appPath.isEmpty, !vaultPath.isEmpty else {
            fail("--app and --vault are required")
        }
        let appURL = URL(fileURLWithPath: appPath)
        let vaultURL = URL(fileURLWithPath: (vaultPath as NSString).expandingTildeInPath)

        do {
            switch cmd {
            case "parked":
                try cmdParked(
                    appURL: appURL,
                    vaultURL: vaultURL,
                    settleMinS: settleMinS,
                    settleMaxS: settleMaxS,
                    postSettleS: postSettleS,
                    withWarmSummon: withWarmSummon,
                    summonTrials: summonTrials,
                    withSwitcher: withSwitcher,
                    switcherTrials: switcherTrials
                )
            case "cold-switcher":
                try cmdColdSwitcher(appURL: appURL, vaultURL: vaultURL, runs: runs, existingIndex: existingIndex)
            case "quit-after-delete":
                try cmdQuitAfterDelete(appURL: appURL, vaultURL: vaultURL)
            case "one-mb":
                try cmdOneMB(appURL: appURL, vaultURL: vaultURL, trials: trials)
            default:
                fail("unknown subcommand: \(cmd)")
            }
        } catch {
            fail(String(describing: error))
        }
    }
}
