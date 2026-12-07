// PaneKit optimized (-O) micro-benchmark, reusing work Mac's method from
// docs/compare/v0.8-performance-evidence.zip (settled-index + unchanged-vault).
//
// Compiled directly with Sources/PaneKit/*.swift via `swiftc -O` by `Scripts/bench`.
// Runs one vault per fresh process so `ri_phys_footprint` starts from an uncontaminated baseline.

import Foundation
import Darwin

private func footprintMiB() -> Double {
    var info = rusage_info_v4()
    let r = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
        }
    }
    return r == 0 ? Double(info.ri_phys_footprint) / 1_048_576.0 : -1
}

private func nowMs() -> Double {
    ProcessInfo.processInfo.systemUptime * 1000.0
}

private func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    if sorted.count == 1 { return sorted[0] }
    let idx = min(sorted.count - 1, max(0, Int(ceil(p * Double(sorted.count))) - 1))
    return sorted[idx]
}

private func median(_ values: [Double]) -> Double {
    let s = values.sorted()
    guard !s.isEmpty else { return 0 }
    let mid = s.count / 2
    return s.count % 2 == 1 ? s[mid] : (s[mid - 1] + s[mid]) / 2.0
}

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("panekit-bench error: \(message)\n".utf8))
    exit(1)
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
                fail("refusing symlinked entry inside bench vault \(vault.path): \(name)")
            }
        }
    }
}

private func assertSafeVault(_ url: URL) {
    let allowedRaw = URL(fileURLWithPath: realUserHomePath())
        .appendingPathComponent("Pane-scratch-bench")
        .standardizedFileURL
        .path
    if isSymlink(allowedRaw) {
        fail("refusing symlinked bench root: \(allowedRaw)")
    }
    var cur = url.standardizedFileURL
    while true {
        if isSymlink(cur.path) {
            fail("refusing symlink component in vault path: \(cur.path)")
        }
        let parent = cur.deletingLastPathComponent()
        if parent.path == cur.path || cur.path == allowedRaw { break }
        cur = parent
    }
    let allowed = URL(fileURLWithPath: allowedRaw).resolvingSymlinksInPath().path
    let resolved = url.standardizedFileURL.resolvingSymlinksInPath().path
    guard resolved == allowed || resolved.hasPrefix(allowed + "/") else {
        fail("refusing vault outside \(allowed): \(resolved)")
    }
    for bad in ["CloudDocs", "Mobile Documents", "Documents/Pane", "Application Support"] where resolved.contains(bad) {
        fail("refusing forbidden vault path: \(resolved)")
    }
    assertNoSymlinksInVault(URL(fileURLWithPath: resolved))
}

private struct QueryStats: Codable {
    var query: String
    /// Total notes matching `query` across the vault (checked against `.bench-manifest.json`).
    var totalMatches: Int
    /// Rows actually materialized/returned in the first page (today equals `totalMatches`;
    /// under D6 pagination this caps at 100 while `totalMatches` keeps the full match count).
    var deliveredRows: Int
    var trials: Int
    var p50Ms: Double
    var p95Ms: Double
    var maxMs: Double
}

private struct WarmRefreshRun: Codable {
    var refreshMs: Double
    var queryMs: Double
    var totalMs: Double
    var matches: Int
}

private struct SizedResult: Codable {
    var kind: String
    var vault: String
    var notes: Int
    var baselineMiB: Double
    var settledMiB: Double
    var initialBuildMs: Double
    var openExistingMs: Double
    var indexBytes: Int64
    var saveMedianMs: Double
    var saveP95Ms: Double
    var deleteMs: Double
    var closeAfterDeleteMs: Double
    var peakAfterDeleteMiB: Double
    var queries: [QueryStats]
    var warmRefreshRuns: [WarmRefreshRun]
    var warmRefreshMedianMs: Double
    var warmQueryMedianMs: Double
    var warmTotalMedianMs: Double
}

private struct OneMBResult: Codable {
    var kind: String
    var vault: String
    var noteBytes: Int
    var loadMedianMs: Double
    var summaryMedianMs: Double
    var matchHitMedianMs: Double
    var matchMissMedianMs: Double
}

private func emitJSON<T: Encodable>(_ value: T) {
    let enc = JSONEncoder()
    enc.outputFormatting = [.sortedKeys]
    guard let data = try? enc.encode(value), let text = String(data: data, encoding: .utf8) else {
        fail("failed to encode JSON")
    }
    print(text)
}

private func runOneMB(vault: URL) {
    let manifestURL = vault.appendingPathComponent(".bench-manifest.json")
    guard let data = try? Data(contentsOf: manifestURL),
          let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let bigName = manifest["big_note"] as? String else {
        fail("missing .bench-manifest.json in \(vault.path)")
    }
    guard !bigName.isEmpty, !bigName.contains("/"), bigName != ".", bigName != ".." else {
        fail("refusing non-basename big_note in manifest: \(bigName)")
    }
    let noteURL = vault.appendingPathComponent(bigName)
    let resolvedVault = vault.standardizedFileURL.resolvingSymlinksInPath().path
    let resolvedParent = noteURL.standardizedFileURL.deletingLastPathComponent().resolvingSymlinksInPath().path
    guard !isSymlink(noteURL.path), resolvedParent == resolvedVault else {
        fail("refusing big_note outside validated vault: \(noteURL.path)")
    }

    var loadTimes: [Double] = []
    var loadedText = ""
    for _ in 0..<5 {
        let t0 = nowMs()
        let (text, _) = (try? VaultIO.loadText(noteURL)) ?? ("", "")
        loadTimes.append(nowMs() - t0)
        loadedText = text
    }
    guard !loadedText.isEmpty else { fail("could not load 1 MiB note at \(noteURL.path)") }

    var summaryTimes: [Double] = []
    for _ in 0..<10 {
        let t0 = nowMs()
        _ = MarkdownDocument.summary(of: loadedText)
        summaryTimes.append(nowMs() - t0)
    }

    let summary = MarkdownDocument.summary(of: loadedText)
    let record = NoteRecord(
        filename: bigName,
        modified: Date(),
        title: summary.title,
        preview: summary.preview,
        text: loadedText,
        availability: .available
    )

    var hitTimes: [Double] = []
    var missTimes: [Double] = []
    for _ in 0..<5 {
        let t0 = nowMs()
        let hit = NoteSearch.match(record: record, query: "東京")
        hitTimes.append(nowMs() - t0)
        guard hit != nil else { fail("positive control failed: 東京 not found in 1 MiB note") }

        let t1 = nowMs()
        let miss = NoteSearch.match(record: record, query: "absentxyz")
        missTimes.append(nowMs() - t1)
        guard miss == nil else { fail("positive control failed: absentxyz matched in 1 MiB note") }
    }

    emitJSON(OneMBResult(
        kind: "panekit_1mb",
        vault: vault.lastPathComponent,
        noteBytes: loadedText.utf8.count,
        loadMedianMs: median(loadTimes),
        summaryMedianMs: median(summaryTimes),
        matchHitMedianMs: median(hitTimes),
        matchMissMedianMs: median(missTimes)
    ))
}

private func measureSQLiteBytes(at dbURL: URL) -> Int64 {
    var total: Int64 = 0
    for suffix in ["", "-wal", "-shm"] {
        var st = stat()
        if lstat(dbURL.path + suffix, &st) == 0 {
            total += st.st_size
        }
    }
    return total
}

private func runSized(vault: URL, maxTrials: Int) {
    let manifestURL = vault.appendingPathComponent(".bench-manifest.json")
    guard let data = try? Data(contentsOf: manifestURL),
          let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let expectedNotes = manifest["notes"] as? Int else {
        fail("missing or invalid .bench-manifest.json in \(vault.path)")
    }
    let expectedMap = (manifest["expected"] as? [String: Int]) ?? [:]
    let isCJKVault = (manifest["kind"] as? String) == "cjk_realistic"

    let cacheDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("panekit-bench-cache-\(getpid())-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: cacheDir) }

    let state = AppState()
    let baseline = footprintMiB()

    let t0 = nowMs()
    let index: SQLiteNoteIndex
    do {
        index = try SQLiteNoteIndex(vault: vault, cacheDirectory: cacheDir)
        try autoreleasepool {
            try index.reconcileAll(vault: vault, batchSize: 250)
        }
        // Reopen cleanly after optimize + checkpoint so query memory reflects settled steady state.
        let dbPath = index.dbURL
        index.close()
        _ = dbPath
    } catch {
        fail("SQLiteNoteIndex build failed: \(error)")
    }
    let buildMs = nowMs() - t0

    let openStart = nowMs()
    let queryIndex: SQLiteNoteIndex
    do {
        queryIndex = try SQLiteNoteIndex(vault: vault, cacheDirectory: cacheDir)
    } catch {
        fail("SQLiteNoteIndex reopen failed: \(error)")
    }
    let openExistingMs = nowMs() - openStart
    var closedQueryIndex = false
    defer { if !closedQueryIndex { queryIndex.close() } }
    let indexBytes = measureSQLiteBytes(at: queryIndex.dbURL)
    let settled = footprintMiB()

    guard queryIndex.totalNotes == expectedNotes else {
        fail("indexed count mismatch: got \(queryIndex.totalNotes), expected \(expectedNotes)")
    }

    var gen = 0
    if !isCJKVault && expectedNotes <= 2_000 {
        for q in ["zephyr", "quasarx", "東"] {
            if let want = expectedMap[q] {
                gen += 1
                let page = autoreleasepool {
                    queryIndex.beginQuery(query: q, generation: gen, state: state, current: nil)
                }
                let got = page?.totalMatches ?? -1
                guard got == want else {
                    fail("positive control failed in \(vault.lastPathComponent) for query '\(q)': got \(got), expected \(want)")
                }
            }
        }
    }

    let benchQueries = isCJKVault
        ? ["", "系统架构", "文件同步", "雪", "东京", "的", "不存在词"]
        : ["", "zephyrk", "session", "quasarxy", "q", "j", "qu", "jq", "雪", "東京", "absentxyz"]
    var queryStats: [QueryStats] = []
    for q in benchQueries {
        var samples: [Double] = []
        var totalMatches = 0
        var deliveredRows = 0
        let budgetStart = nowMs()
        while samples.count < maxTrials {
            gen += 1
            let qt0 = nowMs()
            let page = autoreleasepool {
                queryIndex.beginQuery(query: q, generation: gen, state: state, current: nil)
            }
            let elapsed = nowMs() - qt0
            deliveredRows = page?.rows.count ?? 0
            totalMatches = page?.totalMatches ?? 0
            if samples.isEmpty, let want = expectedMap[q] {
                let wantDelivered = min(want, NoteIndex.pageSize)
                if totalMatches != want {
                    fail("positive control failed in \(vault.lastPathComponent) for query '\(q)': totalMatches=\(totalMatches), expected \(want)")
                }
                if deliveredRows != wantDelivered {
                    fail("delivered page size mismatch in \(vault.lastPathComponent) for query '\(q)': delivered=\(deliveredRows), expected \(wantDelivered)")
                }
            }
            samples.append(elapsed)
            let minTrials = elapsed > 5000.0 ? 1 : 3
            if samples.count >= minTrials && (nowMs() - budgetStart) > 5000.0 {
                break
            }
        }
        let sorted = samples.sorted()
        queryStats.append(QueryStats(
            query: q,
            totalMatches: totalMatches,
            deliveredRows: deliveredRows,
            trials: samples.count,
            p50Ms: median(samples),
            p95Ms: percentile(sorted, 0.95),
            maxMs: sorted.last ?? 0
        ))
    }

    // Warm unchanged-vault reconcile + miss query.
    let missQuery = isCJKVault ? "不存在词" : "absentxyz"
    var warmRuns: [WarmRefreshRun] = []
    for runIdx in 0..<3 {
        let r0 = nowMs()
        do {
            try autoreleasepool { try queryIndex.reconcileAll(vault: vault, batchSize: 500) }
        } catch {
            fail("warm reconcile failed: \(error)")
        }
        let rDone = nowMs()
        gen += 1
        let page = autoreleasepool {
            queryIndex.beginQuery(query: missQuery, generation: gen, state: state, current: nil)
        }
        let qDone = nowMs()
        let total = qDone - r0
        warmRuns.append(WarmRefreshRun(
            refreshMs: rDone - r0,
            queryMs: qDone - rDone,
            totalMs: total,
            matches: page?.totalMatches ?? 0
        ))
        if runIdx == 0 && total > 10_000.0 { break }
    }

    // Measure per-save update cost (FTS5 secure-delete 2-txn update), delete cost, and fast close
    // after one deletion (on the temporary cache dir only — never mutating any vault file).
    let sampleNames = (try? FileManager.default.contentsOfDirectory(atPath: vault.path))?
        .filter { $0.hasSuffix(".md") }.sorted() ?? []
    var saveSamples: [Double] = []
    if let firstName = sampleNames.last,
       let origText = try? String(contentsOf: vault.appendingPathComponent(firstName), encoding: .utf8) {
        let baseNs = Int64(Date().timeIntervalSince1970 * 1_000_000_000.0)
        for round in 1...10 {
            let edited = origText + "\nbench_save_round_\(round)\n"
            let st0 = nowMs()
            try? queryIndex.upsertFromWrite(
                filename: firstName,
                text: edited,
                size: Int64(edited.utf8.count),
                mtimeNs: baseNs + Int64(round * 1000)
            )
            saveSamples.append(nowMs() - st0)
        }
    }
    let saveSorted = saveSamples.sorted()
    let saveMedianMs = median(saveSamples)
    let saveP95Ms = percentile(saveSorted, 0.95)

    var deleteMs = 0.0
    var peakAfterDeleteMiB = footprintMiB()
    if let delName = sampleNames.first {
        let dt0 = nowMs()
        try? queryIndex.forget(delName)
        deleteMs = nowMs() - dt0
        peakAfterDeleteMiB = max(peakAfterDeleteMiB, footprintMiB())
    }
    let ct0 = nowMs()
    queryIndex.close()
    closedQueryIndex = true
    let closeAfterDeleteMs = nowMs() - ct0
    peakAfterDeleteMiB = max(peakAfterDeleteMiB, footprintMiB())

    emitJSON(SizedResult(
        kind: "panekit_sized",
        vault: vault.lastPathComponent,
        notes: expectedNotes,
        baselineMiB: baseline,
        settledMiB: settled,
        initialBuildMs: buildMs,
        openExistingMs: openExistingMs,
        indexBytes: indexBytes,
        saveMedianMs: saveMedianMs,
        saveP95Ms: saveP95Ms,
        deleteMs: deleteMs,
        closeAfterDeleteMs: closeAfterDeleteMs,
        peakAfterDeleteMiB: peakAfterDeleteMiB,
        queries: queryStats,
        warmRefreshRuns: warmRuns,
        warmRefreshMedianMs: median(warmRuns.map(\.refreshMs)),
        warmQueryMedianMs: median(warmRuns.map(\.queryMs)),
        warmTotalMedianMs: median(warmRuns.map(\.totalMs))
    ))
}

@main
struct PaneKitBenchMain {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard !args.isEmpty else {
            fail("usage: panekit-bench [--one-mb] [--trials N] <vault-path>")
        }
        var oneMB = false
        var maxTrials = 15
        var vaultPath: String?
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--one-mb":
                oneMB = true
            case "--trials":
                i += 1
                guard i < args.count, let n = Int(args[i]), n > 0 else { fail("bad --trials") }
                maxTrials = n
            default:
                vaultPath = args[i]
            }
            i += 1
        }
        guard let vaultPath else { fail("missing vault path") }
        let url = URL(fileURLWithPath: (vaultPath as NSString).expandingTildeInPath)
        assertSafeVault(url)
        if oneMB {
            runOneMB(vault: url)
        } else {
            runSized(vault: url, maxTrials: maxTrials)
        }
    }
}
