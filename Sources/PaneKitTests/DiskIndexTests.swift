import Darwin
import Foundation
import os
import PaneKit
import SQLite3

private func makeDiskTestDir(_ prefix: String) -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func waitDiskMain(timeout: TimeInterval = 5.0, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
    return condition()
}

@MainActor
private func runReconcileAndWait(_ service: VaultService) -> Bool {
    var done = false
    var ok = false
    service.startBackgroundReconcile(completion: { succeeded in
        ok = succeeded
        done = true
    })
    guard waitDiskMain(until: { done }) else { return false }
    return ok
}

@MainActor
private func runQueryAndWait(
    _ service: VaultService,
    query: String,
    generation: Int,
    state: AppState = AppState(),
    current: String? = nil,
    order: Settings.NoteOrder = .modified,
    refresh: Bool = false
) -> NoteIndex.Page? {
    var page: NoteIndex.Page?
    service.queryNotes(
        query: query,
        generation: generation,
        state: state,
        current: current,
        order: order,
        refresh: refresh
    ) { result in
        page = result
    }
    _ = waitDiskMain(until: { page != nil })
    return page
}

private func cacheFiles(in dir: URL) -> [URL] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    return names.filter { $0.hasPrefix("index-") }.sorted().map { dir.appendingPathComponent($0) }
}

private func anyFileContains(_ token: String, in files: [URL]) -> Bool {
    let needle = Data(token.utf8)
    for url in files {
        guard let data = try? Data(contentsOf: url) else { continue }
        if data.range(of: needle) != nil { return true }
    }
    return false
}

private func setExactMtime(_ url: URL, sec: Int, nsec: Int) {
    var times = [
        timespec(tv_sec: sec, tv_nsec: nsec),
        timespec(tv_sec: sec, tv_nsec: nsec),
    ]
    _ = url.path.withCString { path in
        utimensat(AT_FDCWD, path, &times, 0)
    }
}

func runDiskIndexTests() {
    Check.suite("Disk index (D1-D3, D5)") {

        Check.test("opening an unchanged note leaves the index untouched (231)") {
            let vault = makeDiskTestDir("pane-unchanged-vault")
            let cache = makeDiskTestDir("pane-unchanged-cache")
            let name = "2026-12-13-1200-unchanged.md"
            let note = vault.appendingPathComponent(name)
            let original = "# Test\n\nbefore\0oldtoken 中文 x\u{300}\u{315}\n"
            try! original.write(to: note, atomically: true, encoding: .utf8)
            let seed = try! SQLiteNoteIndex(vault: vault, cacheDirectory: cache)
            try! seed.reconcileAll(vault: vault)
            seed.close()
            let index = try! SQLiteNoteIndex(vault: vault, cacheDirectory: cache)
            defer { index.close() }

            // A second connection's data_version changes when the writer commits, even
            // if deleting and reinserting identical terms leaves search results unchanged.
            var handle: OpaquePointer?
            guard sqlite3_open_v2(index.dbURL.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
                  let observer = handle else {
                Check.expect(false, "open independent SQLite reader")
                return
            }
            defer { sqlite3_close_v2(observer) }
            func version() -> Int32 {
                var stmt: OpaquePointer?
                defer { sqlite3_finalize(stmt) }
                guard sqlite3_prepare_v2(observer, "PRAGMA data_version", -1, &stmt, nil) == SQLITE_OK,
                      sqlite3_step(stmt) == SQLITE_ROW else {
                    Check.expect(false, "read data_version")
                    return -1
                }
                return sqlite3_column_int(stmt, 0)
            }

            let meta = VaultIO.fileMetadata(of: note)!
            let loaded = try! VaultIO.loadText(note).text
            func submit(_ text: String, mtime: Int64) {
                try! index.upsertFromWrite(filename: name, text: text, size: meta.size, mtimeNs: mtime)
            }
            let before = version()
            submit(loaded, mtime: meta.mtimeNs)
            Check.equal(version(), before, "identical load makes no SQLite commit")

            let edited = loaded.replacingOccurrences(of: "oldtoken", with: "newtoken")
            submit(edited, mtime: meta.mtimeNs)
            let afterEdit = version()
            Check.expect(afterEdit != before, "same size and mtime still accept a change after NUL")
            let newHit = index.beginQuery(query: "newtoken", generation: 1, state: AppState(), current: nil)
            let oldHit = index.beginQuery(query: "oldtoken", generation: 2, state: AppState(), current: nil)
            Check.equal(newHit?.totalMatches, 1, "new body searchable immediately")
            Check.equal(oldHit?.totalMatches, 0, "old body removed immediately")

            let reordered = edited.replacingOccurrences(of: "x\u{300}\u{315}", with: "x\u{315}\u{300}")
            Check.equal(reordered, edited, "canonically equivalent spellings")
            submit(reordered, mtime: meta.mtimeNs)
            let afterReorder = version()
            Check.notEqual(afterReorder, afterEdit, "different UTF-8 still updates the stored text")

            submit(reordered, mtime: meta.mtimeNs + 1)
            Check.notEqual(version(), afterReorder, "metadata changes even when the body matches")
        }

        // §7 item 6a
        Check.test("killed between save and index update, relaunched, finds the new text") {
            MainActor.assumeIsolated {
                let vault = makeDiskTestDir("pane-d3-crash-vault")
                let cache = makeDiskTestDir("pane-d3-crash-cache")
                let deleted = makeDiskTestDir("pane-d3-crash-del")
                let noteName = "2026-12-07-1000-crash-check.md"
                let noteURL = vault.appendingPathComponent(noteName)
                _ = try? VaultIO.write(
                    text: "# Crash Check\n\nbefore_crash_token_alpha\n",
                    to: noteURL,
                    expectedHash: nil
                )

                // Session 1 builds the on-disk SQLite cache and closes cleanly.
                let s1 = VaultService(vault: vault, deletedStore: deleted, cacheDirectory: cache)
                Check.expect(runReconcileAndWait(s1), "session 1 reconcile succeeded")
                Check.expect(s1.isUsingDiskIndex, "session 1 uses SQLite disk index")
                let firstPage = runQueryAndWait(s1, query: "before_crash_token_alpha", generation: 1)
                Check.equal(firstPage?.totalMatches, 1, "initial token indexed")
                s1.shutdown()

                let files = cacheFiles(in: cache)
                Check.expect(files.contains { $0.pathExtension == "sqlite" }, "SQLite cache file exists on disk")

                // Simulate Pane saving to disk and getting SIGKILL'd before indexQueue updated SQLite.
                _ = try? VaultIO.write(
                    text: "# Crash Check\n\nafter_crash_token_beta\n",
                    to: noteURL,
                    expectedHash: nil
                )

                // Session 2 relaunches against the stale SQLite cache and reconciles in background.
                let s2 = VaultService(vault: vault, deletedStore: deleted, cacheDirectory: cache)
                Check.expect(runReconcileAndWait(s2), "session 2 launch reconcile succeeded")
                let newHit = runQueryAndWait(s2, query: "after_crash_token_beta", generation: 1)
                let oldHit = runQueryAndWait(s2, query: "before_crash_token_alpha", generation: 2)
                Check.equal(newHit?.totalMatches, 1, "relaunched Pane finds the saved text")
                Check.equal(newHit?.rows.first?.filename, noteName)
                Check.equal(oldHit?.totalMatches, 0, "stale pre-crash text is gone")
                s2.shutdown()
            }
        }

        // §7 item 6b
        Check.test("note edited, renamed, or deleted while Pane is closed is right after launch") {
            MainActor.assumeIsolated {
                let vault = makeDiskTestDir("pane-d3-offline-vault")
                let cache = makeDiskTestDir("pane-d3-offline-cache")
                let deleted = makeDiskTestDir("pane-d3-offline-del")

                let aURL = vault.appendingPathComponent("2026-12-07-1001-alpha.md")
                let bURL = vault.appendingPathComponent("2026-12-07-1002-bravo.md")
                let bRenamedURL = vault.appendingPathComponent("2026-12-07-1002-bravo-moved.md")
                let cURL = vault.appendingPathComponent("2026-12-07-1003-charlie.md")

                _ = try? VaultIO.write(text: "# Alpha\n\noffline_alpha_v1\n", to: aURL, expectedHash: nil)
                _ = try? VaultIO.write(text: "# Bravo\n\noffline_bravo_body\n", to: bURL, expectedHash: nil)
                _ = try? VaultIO.write(text: "# Charlie\n\noffline_charlie_gone\n", to: cURL, expectedHash: nil)

                let s1 = VaultService(vault: vault, deletedStore: deleted, cacheDirectory: cache)
                Check.expect(runReconcileAndWait(s1), "session 1 reconcile succeeded")
                Check.equal(runQueryAndWait(s1, query: "", generation: 1)?.totalNotes, 3)
                s1.shutdown()

                // Mutate vault while Pane is closed: edit A, rename B, delete C.
                _ = try? VaultIO.write(text: "# Alpha\n\noffline_alpha_v2\n", to: aURL, expectedHash: nil)
                try? FileManager.default.moveItem(at: bURL, to: bRenamedURL)
                try? FileManager.default.removeItem(at: cURL)

                let s2 = VaultService(vault: vault, deletedStore: deleted, cacheDirectory: cache)
                // Saved cache answers immediately at launch before reconcile runs (D3 layer 3).
                let immediate = runQueryAndWait(s2, query: "offline_bravo_body", generation: 1)
                Check.equal(immediate?.totalMatches, 1, "saved index answers immediately before reconcile")

                Check.expect(runReconcileAndWait(s2), "session 2 reconcile succeeded")
                let all = runQueryAndWait(s2, query: "", generation: 2)
                Check.equal(all?.totalNotes, 2, "deleted note removed after reconcile")
                Check.equal(runQueryAndWait(s2, query: "offline_alpha_v2", generation: 3)?.totalMatches, 1, "edited note found")
                Check.equal(runQueryAndWait(s2, query: "offline_alpha_v1", generation: 4)?.totalMatches, 0, "old text gone")
                let renamed = runQueryAndWait(s2, query: "offline_bravo_body", generation: 5)
                Check.equal(renamed?.totalMatches, 1, "renamed note found")
                Check.equal(renamed?.rows.first?.filename, "2026-12-07-1002-bravo-moved.md", "new filename reflected")
                Check.equal(runQueryAndWait(s2, query: "offline_charlie_gone", generation: 6)?.totalMatches, 0, "deleted note absent")
                s2.shutdown()
            }
        }

        // §7 item 6c
        Check.test("a deleted note's text is gone from the index files after quit") {
            MainActor.assumeIsolated {
                let vault = makeDiskTestDir("pane-d3-purge-vault")
                let cache = makeDiskTestDir("pane-d3-purge-cache")
                let deleted = makeDiskTestDir("pane-d3-purge-del")

                let canary = "CANARY_SECRET_739104_ZXQ"
                let shortCanary = "739104"
                let victimName = "2026-12-07-1010-victim.md"
                let keeperName = "2026-12-07-1011-keeper.md"
                _ = try? VaultIO.write(
                    text: "# Victim Secret\n\n\(canary) sensitive line\n",
                    to: vault.appendingPathComponent(victimName),
                    expectedHash: nil
                )
                _ = try? VaultIO.write(
                    text: "# Keeper\n\nordinary keeper prose\n",
                    to: vault.appendingPathComponent(keeperName),
                    expectedHash: nil
                )

                let s1 = VaultService(vault: vault, deletedStore: deleted, cacheDirectory: cache)
                Check.expect(runReconcileAndWait(s1), "initial reconcile succeeded")
                Check.equal(runQueryAndWait(s1, query: canary, generation: 1)?.totalMatches, 1, "canary indexed before delete")

                // Delete through VaultService.delete (moves to Recently Deleted + forgets from index).
                var deleteOK = false
                var deleteDone = false
                s1.delete(victimName) { stored in
                    deleteOK = stored != nil
                    deleteDone = true
                }
                Check.expect(waitDiskMain(until: { deleteDone }), "delete completed")
                Check.expect(deleteOK, "delete returned true")
                Check.equal(runQueryAndWait(s1, query: canary, generation: 2)?.totalMatches, 0, "canary gone from live queries")

                // Clean quit closes and purges deleted text from all index files.
                s1.shutdown()

                let files = cacheFiles(in: cache)
                Check.expect(files.contains { $0.pathExtension == "sqlite" }, "SQLite file exists after quit")
                Check.equal(anyFileContains(canary, in: files), false, "full canary absent from all index files after quit")
                Check.equal(anyFileContains(shortCanary, in: files), false, "canary digits absent from all index files after quit")
                Check.equal(anyFileContains("Victim Secret", in: files), false, "deleted title absent from all index files after quit")
                Check.equal(anyFileContains("ordinary keeper prose", in: files), true, "keeper note stays in index file")
            }
        }

        // D1: corrupt cache, schema mismatch, unwritable cache, hidden fallback setting
        Check.test("corrupt cache or schema mismatch drops and rebuilds; unwritable or disabled falls back in-memory (D1)") {
            MainActor.assumeIsolated {
                let vault = makeDiskTestDir("pane-d1-fallback-vault")
                let cache = makeDiskTestDir("pane-d1-fallback-cache")
                let deleted = makeDiskTestDir("pane-d1-fallback-del")
                _ = try? VaultIO.write(
                    text: "# Resilience\n\nresilient_token_check\n",
                    to: vault.appendingPathComponent("2026-12-07-1020-resilience.md"),
                    expectedHash: nil
                )

                // 1. Build a valid cache, then corrupt it with garbage bytes.
                let s1 = VaultService(vault: vault, deletedStore: deleted, cacheDirectory: cache)
                Check.expect(runReconcileAndWait(s1), "initial build ok")
                guard let dbURL = s1.indexCacheURL else {
                    Check.expect(false, "expected non-nil indexCacheURL")
                    return
                }
                s1.shutdown()

                try? Data("NOT A VALID SQLITE DATABASE AT ALL".utf8).write(to: dbURL)
                let s2 = VaultService(vault: vault, deletedStore: deleted, cacheDirectory: cache)
                Check.expect(runReconcileAndWait(s2), "corrupt cache silently rebuilt")
                Check.expect(s2.isUsingDiskIndex, "still using SQLite after rebuild")
                Check.equal(runQueryAndWait(s2, query: "resilient_token_check", generation: 1)?.totalMatches, 1)
                s2.shutdown()

                // 2. Bump PRAGMA user_version to an incompatible schema version.
                var db: OpaquePointer?
                if sqlite3_open(dbURL.path, &db) == SQLITE_OK, let db {
                    sqlite3_exec(db, "PRAGMA user_version = 999;", nil, nil, nil)
                    sqlite3_close(db)
                }
                let s3 = VaultService(vault: vault, deletedStore: deleted, cacheDirectory: cache)
                Check.expect(runReconcileAndWait(s3), "schema mismatch silently rebuilt")
                Check.equal(runQueryAndWait(s3, query: "resilient_token_check", generation: 1)?.totalMatches, 1)
                s3.shutdown()

                // 3. Unwritable cache path (regular file instead of directory) falls back to in-memory.
                let blockedFile = makeDiskTestDir("pane-d1-blocked").appendingPathComponent("not-a-dir")
                try? Data("x".utf8).write(to: blockedFile)
                let s4 = VaultService(vault: vault, deletedStore: deleted, cacheDirectory: blockedFile)
                Check.expect(runReconcileAndWait(s4), "fallback reconcile works")
                Check.equal(s4.isUsingDiskIndex, false, "unwritable cache falls back to in-memory")
                Check.equal(runQueryAndWait(s4, query: "resilient_token_check", generation: 1)?.totalMatches, 1)
                s4.shutdown()

                // 4. Hidden setting useDiskIndex = false uses in-memory path and writes no SQLite file.
                let disabledCache = makeDiskTestDir("pane-d1-disabled-cache")
                let s5 = VaultService(
                    vault: vault, deletedStore: deleted, cacheDirectory: disabledCache, useDiskIndex: false
                )
                Check.expect(runReconcileAndWait(s5), "disabled-disk reconcile works")
                Check.equal(s5.isUsingDiskIndex, false, "useDiskIndex=false stays in-memory")
                Check.equal(cacheFiles(in: disabledCache).isEmpty, true, "no index files created when disabled")
                Check.equal(runQueryAndWait(s5, query: "resilient_token_check", generation: 1)?.totalMatches, 1)
                s5.shutdown()
            }
        }

        // D2: Differential corpus test — SQLite path vs today's NoteIndex oracle
        Check.test("SQLite search matches NoteIndex oracle across short, mixed-case, CJK, Unicode, and punctuation (D2)") {
            MainActor.assumeIsolated {
                let vault = makeDiskTestDir("pane-d2-diff-vault")
                let cache = makeDiskTestDir("pane-d2-diff-cache")
                let deleted = makeDiskTestDir("pane-d2-diff-del")
                let base = Date(timeIntervalSince1970: 1_788_000_000)

                let fixtures: [(name: String, body: String, offsetSec: Double, evicted: Bool)] = [
                    ("2026-12-01-1000-weekly-notes.md", "# Weekly — Notes\n\nSome QuasarXY token inside session.\n", 10, false),
                    ("2026-12-01-1001-mixed.md", "# Plain Title\n\nMixedCaseNeedle and session here.\n", 20, false),
                    ("2026-12-01-1002-crlf.md", "# CRLF Note\r\n\r\nline1\r\nbody line2 session\r\n", 30, false),
                    ("2026-12-01-1003-cjk1.md", "# 笔记一\n\n冬天的雪很美，记录 session。\n", 40, false),
                    ("2026-12-01-1004-cjk2.md", "# 笔记二\n\n明天去東京旅行，顺路去東侧。\n", 50, false),
                    ("2026-12-01-1005-compat.md", "# Compat\n\n漢字 豈 測試，不是普通。\n", 60, false),
                    ("2026-12-01-1006-nfd.md", "# Accent NFD\n\nVisit Cafe\u{0301} tomorrow only.\n", 70, false),
                    ("2026-12-01-1007-nfc.md", "# Accent NFC\n\nVisit Café and later plain Cafe!\n", 80, false),
                    ("2026-12-01-1008-kana.md", "# Kana\n\nか\u{3099}っこう に いく\n", 90, false),
                    ("2026-12-01-1009-hangul.md", "# Hangul\n\n서울 대한민국 테스트\n", 100, false),
                    ("2026-12-01-1010-kelvin.md", "# Physics\n\n300 \u{212A}elvin temperature\n", 110, false),
                    ("2026-12-01-1011-german.md", "# German\n\nGroße Straße in Berlin\n", 120, false),
                    ("2026-12-01-1012-emoji.md", "# Emoji\n\n👨‍👩‍👧‍👦 family target 🚀 end\n", 130, false),
                    ("2026-12-01-1013-punct.md", "# Punctuation\n\nfoo.bar/baz?x=1&y=2 c++ \"quoted\" NOT OR AND a*b\n", 140, false),
                    ("2026-12-01-1014-evicted.md", "# Hidden Cloud Body\n\nnever_read_cloud_token\n", 150, true),
                ]

                let evictedNames = Set(fixtures.filter(\.evicted).map(\.name))
                for f in fixtures {
                    let url = vault.appendingPathComponent(f.name)
                    try? Data(f.body.utf8).write(to: url)
                    let sec = Int(base.timeIntervalSince1970 + f.offsetSec)
                    setExactMtime(url, sec: sec, nsec: 0)
                }

                let avail: @Sendable (URL) -> NoteAvailability = { url in
                    if evictedNames.contains(url.lastPathComponent) {
                        let sz = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                        return .evicted(logicalSize: sz)
                    }
                    return VaultIO.availability(of: url)
                }

                var state = AppState()
                state.notes["2026-12-01-1003-cjk1.md"] = NoteState(
                    lastOpened: base.addingTimeInterval(500), isPinned: true
                )

                // Reference oracle: in-memory NoteIndex.
                let oracle = NoteIndex()
                _ = try? oracle.refresh(vault: vault, availabilityOf: avail)

                // Disk SQLite index via VaultService.
                let service = VaultService(
                    vault: vault, deletedStore: deleted, cacheDirectory: cache, availabilityOf: avail
                )
                Check.expect(runReconcileAndWait(service), "differential reconcile succeeded")
                Check.expect(service.isUsingDiskIndex, "differential test actually used SQLite disk index")

                let queries = [
                    "",
                    "wknotes",
                    "2026-12",
                    "q",
                    "j",
                    "qu",
                    "jq",
                    "QuasarXY",
                    "quasarxy",
                    "NEEDLE",
                    "session",
                    "absentxyz",
                    "雪",
                    "東",
                    "東京",
                    "豈",
                    "café",
                    "cafe\u{0301}",
                    "cafe",
                    "がっこう",
                    "대한",
                    "kelvin",
                    "straße",
                    "strasse",
                    "🚀",
                    "👨‍👩‍👧‍👦",
                    "target",
                    "bar/baz?x=1",
                    "c++",
                    "\"quoted\"",
                    "NOT OR AND",
                    "a*b",
                    "\nbody",
                    "evicted",
                    "never_read_cloud_token",
                ]

                let fixedNow = base.addingTimeInterval(3600)
                var gen = 0
                for q in queries {
                    for order in Settings.NoteOrder.allCases {
                        gen += 1
                        let want = oracle.beginQuery(
                            query: q,
                            generation: gen,
                            state: state,
                            current: "2026-12-01-1000-weekly-notes.md",
                            order: order,
                            now: fixedNow
                        )
                        // Compare against VaultService with deterministic ordering/rows (ignoring relative-time clock drift by comparing core fields).
                        let got = runQueryAndWait(
                            service,
                            query: q,
                            generation: gen,
                            state: state,
                            current: "2026-12-01-1000-weekly-notes.md",
                            order: order
                        )
                        Check.equal(got?.totalNotes, want?.totalNotes, "totalNotes mismatch for q='\(q)' order=\(order)")
                        Check.equal(got?.totalMatches, want?.totalMatches, "totalMatches mismatch for q='\(q)' order=\(order)")
                        Check.equal(got?.rows.map(\.filename), want?.rows.map(\.filename), "filename order mismatch for q='\(q)' order=\(order)")
                        Check.equal(got?.rows.map(\.title), want?.rows.map(\.title), "title mismatch for q='\(q)' order=\(order)")
                        Check.equal(got?.rows.map(\.preview), want?.rows.map(\.preview), "preview mismatch for q='\(q)' order=\(order)")
                        Check.equal(got?.rows.map(\.match), want?.rows.map(\.match), "snippet mismatch for q='\(q)' order=\(order)")
                    }
                }
                service.shutdown()
            }
        }

        // D3: Whole-nanosecond mtime + availability change + FSEvents path reconcile
        Check.test("whole-nanosecond mtime and availability changes trigger re-index without materialising evicted notes (D3)") {
            MainActor.assumeIsolated {
                let vault = makeDiskTestDir("pane-d3-meta-vault")
                let cache = makeDiskTestDir("pane-d3-meta-cache")
                let deleted = makeDiskTestDir("pane-d3-meta-del")
                let name = "2026-12-07-1030-nano.md"
                let url = vault.appendingPathComponent(name)
                try? Data("# Nano V1\n\naaaabbbb\n".utf8).write(to: url)
                setExactMtime(url, sec: 1_789_650_413, nsec: 102_628_117)

                let evictedFlag = OSAllocatedUnfairLock(initialState: false)
                let avail: @Sendable (URL) -> NoteAvailability = { u in
                    let ev = evictedFlag.withLock { $0 }
                    if u.lastPathComponent == name && ev {
                        return .evicted(logicalSize: 19)
                    }
                    return VaultIO.availability(of: u)
                }

                let service = VaultService(
                    vault: vault, deletedStore: deleted, cacheDirectory: cache, availabilityOf: avail
                )
                Check.expect(runReconcileAndWait(service), "initial reconcile succeeded")
                Check.equal(runQueryAndWait(service, query: "aaaabbbb", generation: 1)?.totalMatches, 1)

                // Same byte length (19 B), same integer second, ONLY nanoseconds differ (+114 ns).
                try? Data("# Nano V2\n\nccccdddd\n".utf8).write(to: url)
                setExactMtime(url, sec: 1_789_650_413, nsec: 102_628_231)

                var pathDone = false
                service.reconcilePaths([name]) { pathDone = true }
                Check.expect(waitDiskMain(until: { pathDone }), "reconcilePaths finished")
                Check.equal(runQueryAndWait(service, query: "ccccdddd", generation: 2)?.totalMatches, 1, "sub-second mtime change detected")
                Check.equal(runQueryAndWait(service, query: "aaaabbbb", generation: 3)?.totalMatches, 0, "old content replaced")

                // Evict note (same size, same exact mtime): cached text survives eviction (decision 13).
                evictedFlag.withLock { $0 = true }
                pathDone = false
                service.reconcilePaths([name]) { pathDone = true }
                Check.expect(waitDiskMain(until: { pathDone }), "evict reconcilePaths finished")
                Check.equal(runQueryAndWait(service, query: "ccccdddd", generation: 4)?.totalMatches, 1, "previously read text survives eviction")

                // Materialise note with new bytes (still same size & same exact mtime — only availability flipped).
                try? Data("# Nano V3\n\neeeeffff\n".utf8).write(to: url)
                setExactMtime(url, sec: 1_789_650_413, nsec: 102_628_231)
                evictedFlag.withLock { $0 = false }
                pathDone = false
                service.reconcilePaths([name]) { pathDone = true }
                Check.expect(waitDiskMain(until: { pathDone }), "materialize reconcilePaths finished")
                Check.equal(runQueryAndWait(service, query: "eeeeffff", generation: 5)?.totalMatches, 1, "materialisation re-reads even when size and mtime match")
                service.shutdown()
            }
        }

        // D5: First-launch batched background build reports progress and never blocks writes
        Check.test("first-launch background indexing reports partial progress and never blocks saves (D5)") {
            MainActor.assumeIsolated {
                let vault = makeDiskTestDir("pane-d5-batch-vault")
                let cache = makeDiskTestDir("pane-d5-batch-cache")
                let deleted = makeDiskTestDir("pane-d5-batch-del")
                for i in 1...60 {
                    let name = String(format: "2026-12-07-%04d-batch-%03d.md", i, i)
                    _ = try? VaultIO.write(
                        text: "# Batch \(i)\n\nbody_token_\(i)\n",
                        to: vault.appendingPathComponent(name),
                        expectedHash: nil
                    )
                }

                let service = VaultService(
                    vault: vault,
                    deletedStore: deleted,
                    cacheDirectory: cache,
                    reconcileBatchSize: 10
                )

                var sawPartialProgress = false
                var reconcileFinished = false
                service.startBackgroundReconcile(
                    onProgress: { indexed, total in
                        if indexed > 0 && indexed < total { sawPartialProgress = true }
                    },
                    completion: { ok in
                        reconcileFinished = ok
                    }
                )

                // Immediately save a new note while background indexing is running.
                var createdName: String?
                service.create(text: "# Urgent Save\n\nurgent_save_token\n") { res in
                    if case .success(let c) = res { createdName = c.filename }
                }
                Check.expect(waitDiskMain(until: { createdName != nil }), "save completed while background indexing ran")
                Check.expect(waitDiskMain(until: { reconcileFinished }), "background batch reconcile completed")
                Check.expect(sawPartialProgress, "reported partial indexing progress for D5 footer")

                let finalAll = runQueryAndWait(service, query: "", generation: 1)
                Check.equal(finalAll?.totalNotes, 61)
                Check.equal(finalAll?.indexedNotes, 61)
                Check.equal(runQueryAndWait(service, query: "urgent_save_token", generation: 2)?.totalMatches, 1)
                Check.equal(runQueryAndWait(service, query: "body_token_60", generation: 3)?.totalMatches, 1)
                service.shutdown()
            }
        }

        // D3: FSEvents flags, external-delete purge, case-only rename, and >256 high-cardinality query
        Check.test("FSEvents full-reconcile flags, case-only rename, external delete purge, and >256 body hits") {
            MainActor.assumeIsolated {
                // 1. VaultWatcher flag classification
                Check.equal(VaultWatcher.needsFullReconcile(flags: 0x00019000), false, "evict flags do not force full reconcile")
                Check.equal(VaultWatcher.needsFullReconcile(flags: 0x0001d400), false, "download flags do not force full reconcile")
                Check.equal(VaultWatcher.needsFullReconcile(flags: FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped)), true)
                Check.equal(VaultWatcher.needsFullReconcile(flags: FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped)), true)
                Check.equal(VaultWatcher.needsFullReconcile(flags: FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)), true)
                Check.equal(VaultWatcher.needsFullReconcile(flags: FSEventStreamEventFlags(kFSEventStreamEventFlagEventIdsWrapped)), true)
                Check.equal(VaultWatcher.needsFullReconcile(flags: FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)), true)

                // 2. External delete reconciled at launch + quit purges text; case-only spelling rename keeps 1 row.
                let vault = makeDiskTestDir("pane-d3-edge-vault")
                let cache = makeDiskTestDir("pane-d3-edge-cache")
                let deleted = makeDiskTestDir("pane-d3-edge-del")
                let extCanary = "EXT_DELETE_CANARY_554433"
                let extURL = vault.appendingPathComponent("2026-12-07-1100-ext.md")
                let upperURL = vault.appendingPathComponent("2026-12-07-1101-MixedCase.md")
                let lowerURL = vault.appendingPathComponent("2026-12-07-1101-mixedcase.md")
                _ = try? VaultIO.write(text: "# Ext\n\n\(extCanary)\n", to: extURL, expectedHash: nil)
                _ = try? VaultIO.write(text: "# Spelling\n\nkeep_me_text\n", to: upperURL, expectedHash: nil)

                let s1 = VaultService(vault: vault, deletedStore: deleted, cacheDirectory: cache)
                Check.expect(runReconcileAndWait(s1), "s1 reconcile")
                s1.shutdown()

                try? FileManager.default.removeItem(at: extURL)
                try? FileManager.default.moveItem(at: upperURL, to: lowerURL)

                let s2 = VaultService(vault: vault, deletedStore: deleted, cacheDirectory: cache)
                Check.expect(runReconcileAndWait(s2), "s2 reconcile")
                let all = runQueryAndWait(s2, query: "", generation: 1)
                Check.equal(all?.totalNotes, 1, "case-only rename does not duplicate rows")
                Check.equal(all?.rows.first?.filename, "2026-12-07-1101-mixedcase.md", "keeps on-disk spelling")
                s2.shutdown()

                let files = cacheFiles(in: cache)
                Check.equal(anyFileContains(extCanary, in: files), false, "externally deleted text gone after quit")

                // 3. High-cardinality query (>256 body hits) keeps title hits first, exact totalMatches, and snippets.
                let bigVault = makeDiskTestDir("pane-d2-big-vault")
                let bigCache = makeDiskTestDir("pane-d2-big-cache")
                let bigDel = makeDiskTestDir("pane-d2-big-del")
                for i in 1...300 {
                    let name = String(format: "2026-12-01-%04d-n%03d.md", i, i)
                    let title = i == 42 ? "# Session Special" : "# Note \(i)"
                    _ = try? VaultIO.write(
                        text: "\(title)\n\nEvery note mentions session in its body \(i).\n",
                        to: bigVault.appendingPathComponent(name),
                        expectedHash: nil
                    )
                }
                let s3 = VaultService(vault: bigVault, deletedStore: bigDel, cacheDirectory: bigCache)
                Check.expect(runReconcileAndWait(s3), "300-note reconcile")
                let page = runQueryAndWait(s3, query: "session", generation: 1)
                Check.equal(page?.totalMatches, 300, "exact totalMatches across >256 body hits")
                Check.equal(page?.rows.count, 100, "capped at 100 rows")
                Check.equal(page?.rows.first?.filename, "2026-12-01-0042-n042.md", "title hit ranks ahead of body hits")
                Check.expect(page?.rows.first?.match == nil, "title hit keeps preview")
                Check.expect(page?.rows.dropFirst().first?.match?.hit.lowercased() == "session", "body hits get snippets")
                s3.shutdown()
            }
        }

        Check.test("both search indexes use small blocks across real edits (232)") {
            let vault = makeDiskTestDir("pane-blocks-vault")
            let cache = makeDiskTestDir("pane-blocks-cache")
            let index = try! SQLiteNoteIndex(vault: vault, cacheDirectory: cache)
            let name = "2026-12-13-1200-blocks.md"
            // Enough distinct trigrams and short tokens to span several blocks in each table.
            let body = String((0..<500).map { Character(UnicodeScalar(0x4E00 + $0)!) })
            for edit in 1...3 {
                let text = "# Note\n\n\(body)\nrevision\(edit) 雪\(edit)\n"
                try! index.upsertFromWrite(
                    filename: name, text: text, size: Int64(text.utf8.count), mtimeNs: Int64(edit)
                )
            }
            index.close()
            let reopened = try! SQLiteNoteIndex(vault: vault, cacheDirectory: cache)
            defer { reopened.close() }
            let queries = [("revision3", 1), ("雪3", 1), ("revision2", 0), ("雪2", 0)]
            for (generation, test) in queries.enumerated() {
                let (query, hits) = test
                let page = reopened.beginQuery(query: query, generation: generation, state: AppState(), current: nil)
                Check.equal(page?.totalMatches, hits, "after reopen: \(query)")
            }

            // Measure stored blocks rather than timing a commit on the CI runner.
            var handle: OpaquePointer?
            guard sqlite3_open_v2(reopened.dbURL.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
                  let db = handle else {
                Check.expect(false, "open index for block measurement")
                return
            }
            defer { sqlite3_close_v2(db) }
            for table in ["notes_fts", "notes_short_fts"] {
                var stmt: OpaquePointer?
                defer { sqlite3_finalize(stmt) }
                let sql = "SELECT max(length(block)) FROM \(table)_data"
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
                      sqlite3_step(stmt) == SQLITE_ROW else {
                    Check.expect(false, "read \(table) blocks")
                    continue
                }
                let bytes = sqlite3_column_int(stmt, 0)
                Check.expect(bytes > 0 && bytes <= 512, "\(table) largest block was \(bytes) bytes")
            }
        }

        // Regression (2026-12-07): querying mid-build must never pin an active SQLite read statement
        // that blocks WAL checkpointing (previously caused a 915 MiB -wal while .sqlite stayed 0 B).
        Check.test("queries do not pin WAL checkpoints during or after a bulk build") {
            MainActor.assumeIsolated {
                let vault = makeDiskTestDir("pane-wal-vault")
                let cache = makeDiskTestDir("pane-wal-cache")
                for i in 1...260 {
                    let name = String(format: "2026-12-07-%04d-wal-%03d.md", i, i)
                    let body = "# Wal Note \(i)\n\n" + String(repeating: "session token \(i) alpha beta gamma ", count: 25) + "\n"
                    _ = try? VaultIO.write(text: body, to: vault.appendingPathComponent(name), expectedHash: nil)
                }

                let idx = try! SQLiteNoteIndex(vault: vault, cacheDirectory: cache)
                var plan = try! idx.beginReconcile(vault: vault)
                // Index first batch, then run a query that calls `selectSingleText` (preview + body),
                // then finish the bulk build (triggers `optimizeFTS` + WAL checkpoint).
                _ = try! idx.stepReconcile(&plan, vault: vault, batchSize: 50)
                let midPage = idx.beginQuery(query: "session", generation: 1, state: AppState(), current: nil)
                Check.expect((midPage?.rows.count ?? 0) > 0, "mid-build query returned rows")

                while !plan.isComplete {
                    _ = try! idx.stepReconcile(&plan, vault: vault, batchSize: 50)
                }

                let fm = FileManager.default
                let mainSize = (try? fm.attributesOfItem(atPath: idx.dbURL.path)[.size] as? Int64) ?? 0
                let walSize = (try? fm.attributesOfItem(atPath: idx.dbURL.path + "-wal")[.size] as? Int64) ?? 0
                Check.expect(mainSize > 100_000, "main .sqlite file holds checkpointed data (got \(mainSize) B)")
                Check.expect(walSize < 65_536, "WAL file is truncated after bulk build (got \(walSize) B)")
                idx.close()
            }
        }

        // After step 3 item 1 (2026-12-07): launch skips whole-file `quick_check`, and runtime
        // SQLITE_CORRUPT on a query or write silently drops and rebuilds the index.
        Check.test("open skips whole-file quick_check and rebuilds when query or write hits corruption (227)") {
            MainActor.assumeIsolated {
                func corruptTablePage(dbURL: URL, table: String) -> Bool {
                    var handle: OpaquePointer?
                    guard sqlite3_open_v2(dbURL.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
                          let db = handle else { return false }
                    defer { sqlite3_close_v2(db) }
                    func queryInt(_ sql: String) -> Int? {
                        var stmt: OpaquePointer?
                        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
                        defer { sqlite3_finalize(stmt) }
                        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
                        return Int(sqlite3_column_int(stmt, 0))
                    }
                    guard let pageSize = queryInt("PRAGMA page_size;"),
                          let rootPage = queryInt("SELECT rootpage FROM sqlite_master WHERE name = '\(table)' LIMIT 1;"),
                          rootPage > 1 else { return false }
                    sqlite3_close_v2(db)
                    handle = nil

                    guard let fh = try? FileHandle(forUpdating: dbURL) else { return false }
                    defer { try? fh.close() }
                    let offset = UInt64((rootPage - 1) * pageSize)
                    fh.seek(toFileOffset: offset)
                    // Overwrite the B-tree page header & interior bytes with invalid values so
                    // SQLite reports SQLITE_CORRUPT as soon as `table` is read or written.
                    fh.write(Data(repeating: 0xFF, count: min(512, pageSize)))
                    return true
                }

                let vault = makeDiskTestDir("pane-corrupt-vault")
                let cache = makeDiskTestDir("pane-corrupt-cache")
                let deleted = makeDiskTestDir("pane-corrupt-del")
                for i in 1...60 {
                    let name = String(format: "2026-12-07-%04d-corrupt-%03d.md", i, i)
                    let body = "# Corrupt Test \(i)\n\n" + String(repeating: "shared paragraph text ", count: 20)
                        + " unique_corrupt_token_\(i)\n"
                    _ = try? VaultIO.write(text: body, to: vault.appendingPathComponent(name), expectedHash: nil)
                }

                let s0 = VaultService(vault: vault, deletedStore: deleted, cacheDirectory: cache)
                Check.expect(runReconcileAndWait(s0), "initial build succeeded")
                s0.shutdown()

                // Reconciling an unchanged existing index must not spam onProgress across verify batches (227).
                let sUnchanged = VaultService(
                    vault: vault, deletedStore: deleted, cacheDirectory: cache, reconcileBatchSize: 10
                )
                var unchangedProgressCalls = 0
                var unchangedDone = false
                sUnchanged.startBackgroundReconcile(
                    onProgress: { _, _ in unchangedProgressCalls += 1 },
                    completion: { ok in unchangedDone = ok }
                )
                Check.expect(waitDiskMain(until: { unchangedDone }), "unchanged existing-index reconcile finished")
                Check.equal(unchangedProgressCalls, 0, "unchanged existing-index verify batches emit zero progress spam")
                sUnchanged.shutdown()

                let dbURL = SQLiteNoteIndex.cacheURL(for: vault, in: cache)
                Check.expect(corruptTablePage(dbURL: dbURL, table: "notes_fts_data"), "corrupted notes_fts_data root page")

                // 1. Opening directly must NOT wipe the DB via whole-file `quick_check`:
                //    page 1 (`user_version`, `sqlite_master`) and `notes` metadata are intact.
                let opened = try! SQLiteNoteIndex(vault: vault, cacheDirectory: cache)
                Check.equal(opened.totalNotes, 60, "open skipped whole-file quick_check and kept metadata")
                Check.equal(opened.indexedNotes, 60, "existing metadata loaded immediately at open")
                opened.close()

                // 2. Runtime corruption on a QUERY triggers automatic rebuild + reconcile.
                let s1 = VaultService(vault: vault, deletedStore: deleted, cacheDirectory: cache)
                var gen1 = 1
                // First query hits SQLITE_CORRUPT on `notes_fts_data` and triggers rebuild + reconcile.
                let firstQuery = runQueryAndWait(s1, query: "unique_corrupt_token_42", generation: gen1)
                Check.expect(firstQuery != nil, "query hitting corruption still returns cleanly")
                let recoveredAfterQuery = waitDiskMain(timeout: 5.0) {
                    gen1 += 1
                    return runQueryAndWait(s1, query: "unique_corrupt_token_42", generation: gen1)?.totalMatches == 1
                }
                Check.expect(recoveredAfterQuery, "query hitting SQLITE_CORRUPT silently rebuilt index from disk")
                s1.shutdown()

                // 3. Runtime corruption on a WRITE triggers automatic rebuild + keeps the new save + reconciles vault.
                Check.expect(corruptTablePage(dbURL: dbURL, table: "notes_fts_data"), "re-corrupted notes_fts_data root page")
                let s2 = VaultService(vault: vault, deletedStore: deleted, cacheDirectory: cache)
                var createdOK = false
                s2.create(text: "# Saved After Corrupt\n\nsave_after_corrupt_token\n") { res in
                    if case .success = res { createdOK = true }
                }
                Check.expect(waitDiskMain(until: { createdOK }), "save succeeded despite corrupt index")
                var gen2 = 0
                let recoveredAfterWrite = waitDiskMain(timeout: 5.0) {
                    gen2 += 1
                    let hasNew = runQueryAndWait(s2, query: "save_after_corrupt_token", generation: gen2)?.totalMatches == 1
                    gen2 += 1
                    let hasOld = runQueryAndWait(s2, query: "unique_corrupt_token_42", generation: gen2)?.totalMatches == 1
                    return hasNew && hasOld
                }
                Check.expect(recoveredAfterWrite, "write hitting SQLITE_CORRUPT rebuilt index and kept both new and existing notes")
                s2.shutdown()
            }
        }

        // After step 3 item 2 (2026-12-07): deleted and overwritten note text is purged at delete/update
        // time via FTS5 secure-delete + WAL truncate, with no VACUUM/optimize or `needs_purge` at quit.
        Check.test("deleted and overwritten text leaves index files at delete time without quit VACUUM (227)") {
            MainActor.assumeIsolated {
                let vault = makeDiskTestDir("pane-deltime-vault")
                let cache = makeDiskTestDir("pane-deltime-cache")
                let deleted = makeDiskTestDir("pane-deltime-del")

                let delCanary = "DELTIME_CANARY_991122"
                let renOldCanary = "RENAME_OLD_CANARY_443322"
                let delName = "2026-12-07-1200-deltime.md"
                let renName = "2026-12-07-1201-renold.md"
                let poslistName = "2026-12-07-1202-poslist.md"

                for i in 1...120 {
                    let name = String(format: "2026-12-07-%04d-filler-%03d.md", i, i)
                    let body = "# Filler \(i)\n\n" + String(repeating: "common body prose ", count: 12) + "\n"
                    _ = try? VaultIO.write(text: body, to: vault.appendingPathComponent(name), expectedHash: nil)
                }
                _ = try? VaultIO.write(
                    text: "# Delete Me\n\n\(delCanary)\n",
                    to: vault.appendingPathComponent(delName),
                    expectedHash: nil
                )
                _ = try? VaultIO.write(
                    text: "# Old Title\n\n\(renOldCanary)\n",
                    to: vault.appendingPathComponent(renName),
                    expectedHash: nil
                )
                // Also include a note whose repeated trigram has a 128-191 byte position list
                // (guards against SQLite bug e86d303796 + detail=none bug e1f939f473 across edits).
                let filler = String(repeating: "abcdef ", count: 4)
                let posV1 = "# Poslist\n\n" + (0..<70).map { _ in "xyz " + filler }.joined() + "\n"
                _ = try? VaultIO.write(text: posV1, to: vault.appendingPathComponent(poslistName), expectedHash: nil)

                let s1 = VaultService(vault: vault, deletedStore: deleted, cacheDirectory: cache)
                Check.expect(runReconcileAndWait(s1), "initial reconcile succeeded")

                // Delete `delName` and rename/rewrite `renName` + edit `poslistName` repeatedly.
                var delDone = false
                s1.delete(delName) { _ in delDone = true }
                Check.expect(waitDiskMain(until: { delDone }), "delete completed")

                var renDone = false
                s1.rename(renName, to: "2026-12-07-1201-rennew.md", text: "# Old Title\n\n\(renOldCanary)\n") { _ in
                    renDone = true
                }
                Check.expect(waitDiskMain(until: { renDone }), "rename completed")

                // Overwrite renamed note's text so `renOldCanary` is replaced.
                var writeDone = false
                s1.write(text: "# New Title\n\nbrand_new_replacement_text\n", to: "2026-12-07-1201-rennew.md", expectedHash: nil) { _ in
                    writeDone = true
                }
                Check.expect(waitDiskMain(until: { writeDone }), "rewrite completed")

                // Repeatedly update `poslistName` (same tokens deleted & re-inserted across rounds).
                for round in 1...8 {
                    var saved = false
                    let posNext = "# Poslist\n\n" + (0..<(70 + round)).map { _ in "xyz " + filler }.joined() + " round_\(round)\n"
                    s1.write(text: posNext, to: poslistName, expectedHash: nil) { _ in saved = true }
                    Check.expect(waitDiskMain(until: { saved }), "poslist edit round \(round) saved")
                }

                // Wait for indexQueue to finish processing all Layer 1 updates (via a query barrier).
                Check.equal(runQueryAndWait(s1, query: "round_8", generation: 1)?.totalMatches, 1, "latest poslist edit indexed")
                Check.equal(runQueryAndWait(s1, query: "xy", generation: 2)?.totalMatches, 1, "2-char token survives repeated updates")

                // BEFORE `shutdown()` (simulating a cut-off quit!): deleted & overwritten text must
                // already be gone from `.sqlite`, `-wal`, and `-shm` without needing quit-time VACUUM.
                let filesBeforeQuit = cacheFiles(in: cache)
                Check.equal(
                    anyFileContains(delCanary, in: filesBeforeQuit), false,
                    "deleted note text already absent from index files before quit"
                )
                Check.equal(
                    anyFileContains(renOldCanary, in: filesBeforeQuit), false,
                    "overwritten note text already absent from index files before quit"
                )
                s1.shutdown()

                // Verify FTS5 integrity-check passes and `meta` carries no `needs_purge` row.
                let dbURL = SQLiteNoteIndex.cacheURL(for: vault, in: cache)
                var handle: OpaquePointer?
                Check.equal(sqlite3_open_v2(dbURL.path, &handle, SQLITE_OPEN_READWRITE, nil), SQLITE_OK, "reopen sqlite for integrity check")
                if let db = handle {
                    defer { sqlite3_close_v2(db) }
                    Check.equal(sqlite3_exec(db, "INSERT INTO notes_fts(notes_fts) VALUES('integrity-check');", nil, nil, nil), SQLITE_OK, "notes_fts integrity-check ok")
                    Check.equal(sqlite3_exec(db, "INSERT INTO notes_short_fts(notes_short_fts) VALUES('integrity-check');", nil, nil, nil), SQLITE_OK, "notes_short_fts integrity-check ok")
                    var stmt: OpaquePointer?
                    sqlite3_prepare_v2(db, "SELECT count(*) FROM meta WHERE key = 'needs_purge'", -1, &stmt, nil)
                    sqlite3_step(stmt)
                    Check.equal(sqlite3_column_int(stmt, 0), 0, "no needs_purge flag used")
                    sqlite3_finalize(stmt)
                }
            }
        }

        // After step 3 NUL fix (2026-12-07): sqlite3_bind_text passes exact UTF-8 byte length so
        // embedded NUL bytes do not truncate indexed text.
        Check.test("embedded NUL byte does not truncate indexed body or search matches (227)") {
            MainActor.assumeIsolated {
                let vault = makeDiskTestDir("pane-nul-vault")
                let cache = makeDiskTestDir("pane-nul-cache")
                let deleted = makeDiskTestDir("pane-nul-del")

                let name = "2026-12-07-1230-nul.md"
                let text = "# Nul Header\n\nbefore\u{0000}AFTER_NUL_CANARY_7744\n\u{0000}qz\n"
                _ = try? Data(text.utf8).write(to: vault.appendingPathComponent(name))

                let service = VaultService(vault: vault, deletedStore: deleted, cacheDirectory: cache)
                Check.expect(runReconcileAndWait(service), "reconcile with embedded NUL succeeded")

                let tri = runQueryAndWait(service, query: "AFTER_NUL_CANARY_7744", generation: 1)
                Check.equal(tri?.totalMatches, 1, "3+-char token after embedded NUL is indexed and matched")
                Check.equal(tri?.rows.first?.match?.hit, "AFTER_NUL_CANARY_7744", "snippet preserves text after NUL")

                let short = runQueryAndWait(service, query: "qz", generation: 2)
                Check.equal(short?.totalMatches, 1, "2-char token after embedded NUL is indexed and matched")

                service.shutdown()
            }
        }
    }
}
