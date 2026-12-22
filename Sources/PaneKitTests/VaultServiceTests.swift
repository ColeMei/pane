import Foundation
import os
import PaneKit

private func makeTempDir(_ prefix: String) -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func pumpMain(for seconds: TimeInterval = 0.05) {
    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(seconds))
}

private func waitOnMain(timeout: TimeInterval = 2.0, until condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }
    return condition()
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if fired { return false }
        fired = true
        return true
    }
}

func runVaultServiceTests() {
    Check.suite("VaultService") {

        Check.test("a pending save and drain finish immediately while a search scan is blocked (222)") {
            MainActor.assumeIsolated {
            let vault = makeTempDir("pane-vs-save")
            let deleted = makeTempDir("pane-vs-del")
            let noteURL = vault.appendingPathComponent("note.md")
            _ = try? VaultIO.write(text: "# Original\n", to: noteURL, expectedHash: nil)

            let scanEntered = DispatchSemaphore(value: 0)
            let releaseScan = DispatchSemaphore(value: 0)
            let blockedOnce = OSAllocatedUnfairLock(initialState: false)

            let service = VaultService(
                vault: vault,
                deletedStore: deleted,
                availabilityOf: { url in
                    if url.lastPathComponent == "note.md" {
                        let shouldBlock = blockedOnce.withLock { seen -> Bool in
                            if seen { return false }
                            seen = true
                            return true
                        }
                        if shouldBlock {
                            scanEntered.signal()
                            _ = releaseScan.wait(timeout: .now() + 5)
                        }
                    }
                    return VaultIO.availability(of: url)
                }
            )

            var searchDone = false
            service.rows(query: "missing", state: AppState(), current: nil, refresh: true) { _ in
                searchDone = true
            }
            Check.expect(scanEntered.wait(timeout: .now() + 2) == .success, "search scan started")

            let t0 = Date()
            var writeHash: String?
            service.write(text: "# Saved Ahead Of Search\n", to: "note.md", expectedHash: nil) { result in
                if case .written(let h) = result { writeHash = h }
            }
            let drained = service.drain(timeout: 0.5)
            let elapsed = Date().timeIntervalSince(t0)

            Check.equal(drained, true, "write lane must drain without waiting on search")
            Check.expect(elapsed < 0.3, "drain took \(elapsed)s")
            Check.expect(writeHash != nil, "write reply delivered")
            Check.equal(searchDone, false, "search must still be blocked while save finished")
            Check.equal(
                try? String(contentsOf: noteURL, encoding: .utf8),
                "# Saved Ahead Of Search\n",
                "saved text landed on disk ahead of the blocked search"
            )

            releaseScan.signal()
            Check.expect(waitOnMain(timeout: 2.0) { searchDone }, "search completes after release")
            }
        }

        Check.test("a new draft create and drain finish immediately while an index refresh scans the vault (222)") {
            MainActor.assumeIsolated {
            let vault = makeTempDir("pane-vs-draft")
            let deleted = makeTempDir("pane-vs-del")
            _ = try? VaultIO.write(text: "# Existing\n", to: vault.appendingPathComponent("existing.md"), expectedHash: nil)

            let scanEntered = DispatchSemaphore(value: 0)
            let releaseScan = DispatchSemaphore(value: 0)

            let service = VaultService(
                vault: vault,
                deletedStore: deleted,
                availabilityOf: { url in
                    if url.lastPathComponent == "existing.md" {
                        scanEntered.signal()
                        _ = releaseScan.wait(timeout: .now() + 5)
                    }
                    return VaultIO.availability(of: url)
                }
            )

            var scanDone = false
            service.rows(query: "", state: AppState(), current: nil, refresh: true) { _ in scanDone = true }
            Check.expect(scanEntered.wait(timeout: .now() + 2) == .success, "index scan started")

            var createdName: String?
            service.create(text: "# Draft Title\nbody line\n") { result in
                if case .success(let created) = result { createdName = created.filename }
            }
            let drained = service.drain(timeout: 0.5)

            Check.equal(drained, true, "draft create drains ahead of index scan")
            Check.equal(scanDone, false, "index scan is still blocked")
            Check.expect(createdName != nil, "draft file name returned")
            if let name = createdName {
                Check.equal(
                    try? String(contentsOf: vault.appendingPathComponent(name), encoding: .utf8),
                    "# Draft Title\nbody line\n"
                )
            }

            releaseScan.signal()
            Check.expect(waitOnMain(timeout: 2.0) { scanDone }, "index scan finishes after release")
            }
        }

        Check.test("drain returns false when the write lane times out, and true once it clears (222)") {
            MainActor.assumeIsolated {
            let vault = makeTempDir("pane-vs-timeout")
            let deleted = makeTempDir("pane-vs-del")
            _ = try? VaultIO.write(text: "# Slow\n", to: vault.appendingPathComponent("slow.md"), expectedHash: nil)

            let writeLaneBlocked = DispatchSemaphore(value: 0)
            let releaseWriteLane = DispatchSemaphore(value: 0)

            let service = VaultService(
                vault: vault,
                deletedStore: deleted,
                availabilityOf: { url in
                    if url.lastPathComponent == "slow.md" {
                        writeLaneBlocked.signal()
                        _ = releaseWriteLane.wait(timeout: .now() + 5)
                    }
                    return VaultIO.availability(of: url)
                }
            )

            service.load("slow.md") { _ in }
            Check.expect(writeLaneBlocked.wait(timeout: .now() + 2) == .success, "write lane held")

            Check.equal(service.drain(timeout: 0.05), false, "drain reports timeout while write lane is blocked")

            releaseWriteLane.signal()
            Check.equal(service.drain(timeout: 1.0), true, "drain succeeds once write lane clears")
            }
        }

        Check.test("drain delivers completed write-gate replies synchronously so a follow-up edit lands (222)") {
            MainActor.assumeIsolated {
            let vault = makeTempDir("pane-vs-chain")
            let deleted = makeTempDir("pane-vs-del")
            let noteURL = vault.appendingPathComponent("chain.md")
            _ = try? VaultIO.write(text: "# Zero\n", to: noteURL, expectedHash: nil)

            let service = VaultService(vault: vault, deletedStore: deleted)
            var secondEnqueued = false
            var secondDone = false

            service.write(text: "# First\n", to: "chain.md", expectedHash: nil) { result in
                if case .written(let hash) = result {
                    secondEnqueued = true
                    service.write(text: "# Second\n", to: "chain.md", expectedHash: hash) { _ in
                        secondDone = true
                    }
                }
            }

            // First drain finishes write #1 and runs its completion synchronously on the main thread,
            // which enqueues write #2 without needing RunLoop.main to tick.
            Check.equal(service.drain(timeout: 1.0), true)
            Check.equal(secondEnqueued, true, "write #1 completion ran synchronously inside drain")
            Check.equal(service.drain(timeout: 1.0), true)
            Check.equal(secondDone, true, "write #2 completion ran synchronously inside second drain")
            Check.equal(try? String(contentsOf: noteURL, encoding: .utf8), "# Second\n")
            }
        }

        Check.test("switching vault drops stale search, present, load, and download replies and resets index (222)") {
            MainActor.assumeIsolated {
            let vaultA = makeTempDir("pane-vs-a")
            let vaultB = makeTempDir("pane-vs-b")
            let deleted = makeTempDir("pane-vs-del")

            _ = try? VaultIO.write(text: "# Alpha\nfrom A\n", to: vaultA.appendingPathComponent("alpha.md"), expectedHash: nil)
            _ = try? VaultIO.write(text: "# Beta\nfrom B\n", to: vaultB.appendingPathComponent("beta.md"), expectedHash: nil)

            let scanEntered = DispatchSemaphore(value: 0)
            let releaseScan = DispatchSemaphore(value: 0)
            let downloadEntered = DispatchSemaphore(value: 0)
            let releaseDownload = DispatchSemaphore(value: 0)
            let materializedPaths = OSAllocatedUnfairLock(initialState: [String]())

            let service = VaultService(
                vault: vaultA,
                deletedStore: deleted,
                availabilityOf: { url in
                    if url.deletingLastPathComponent().standardizedFileURL == vaultA.standardizedFileURL,
                       url.lastPathComponent == "alpha.md" {
                        scanEntered.signal()
                        _ = releaseScan.wait(timeout: .now() + 5)
                    }
                    return VaultIO.availability(of: url)
                },
                materialize: { url in
                    materializedPaths.withLock { $0.append(url.path) }
                    downloadEntered.signal()
                    _ = releaseDownload.wait(timeout: .now() + 5)
                }
            )

            var staleSearchFired = false
            var stalePresentFired = false
            var staleDownloadFired = false

            service.rows(query: "", state: AppState(), current: nil, refresh: true) { _ in
                staleSearchFired = true
            }
            service.present { _ in
                stalePresentFired = true
            }
            service.download("alpha.md") { _ in
                staleDownloadFired = true
            }

            Check.expect(scanEntered.wait(timeout: .now() + 2) == .success, "Vault A scan started")
            Check.expect(downloadEntered.wait(timeout: .now() + 2) == .success, "Vault A download started")

            let sessionA = service.currentSession
            let sessionB = service.setVault(vaultB)
            Check.notEqual(sessionA.id, sessionB.id, "setVault mints a new immutable session")
            Check.equal(service.isCurrent(sessionA), false)
            Check.equal(service.isCurrent(sessionB), true)

            releaseScan.signal()
            releaseDownload.signal()

            var titlesInB: [String: String]?
            service.titles(for: ["alpha.md"]) { titlesInB = $0 }
            Check.expect(waitOnMain(timeout: 2.0) { titlesInB != nil }, "titles in Vault B completed")
            pumpMain(for: 0.1)

            Check.equal(staleSearchFired, false, "stale search reply from Vault A dropped")
            Check.equal(stalePresentFired, false, "stale present reply from Vault A dropped")
            Check.equal(staleDownloadFired, false, "stale download reply from Vault A dropped")
            Check.equal(titlesInB?["alpha.md"], nil, "Vault A records cleared from NoteIndex on vault switch")

            let paths = materializedPaths.withLock { $0 }
            Check.equal(paths.count, 1)
            Check.expect(paths.first?.hasPrefix(vaultA.path) == true, "download targeted Vault A only")

            var rowsInB: [SwitcherRow]?
            service.rows(query: "", state: AppState(), current: nil, refresh: true) { rowsInB = $0.rows }
            Check.expect(waitOnMain(timeout: 2.0) { rowsInB != nil }, "Vault B rows loaded")
            Check.equal(rowsInB?.map(\.filename), ["beta.md"], "Vault B lists only Vault B notes")
            }
        }

        Check.test("an in-flight write captured before a vault switch still writes only to the old vault (222)") {
            MainActor.assumeIsolated {
            let vaultA = makeTempDir("pane-vs-wa")
            let vaultB = makeTempDir("pane-vs-wb")
            let deleted = makeTempDir("pane-vs-del")

            _ = try? VaultIO.write(text: "# Gate\n", to: vaultA.appendingPathComponent("gate.md"), expectedHash: nil)
            _ = try? VaultIO.write(text: "# Old A\n", to: vaultA.appendingPathComponent("a.md"), expectedHash: nil)

            let gateEntered = DispatchSemaphore(value: 0)
            let releaseGate = DispatchSemaphore(value: 0)

            let service = VaultService(
                vault: vaultA,
                deletedStore: deleted,
                availabilityOf: { url in
                    if url.lastPathComponent == "gate.md" {
                        gateEntered.signal()
                        _ = releaseGate.wait(timeout: .now() + 5)
                    }
                    return VaultIO.availability(of: url)
                }
            )

            // Hold writeQueue behind gate.md, enqueue a write belonging to Session A, then switch to B.
            service.load("gate.md") { _ in }
            Check.expect(gateEntered.wait(timeout: .now() + 2) == .success, "gate held writeQueue")

            var staleWriteReplyFired = false
            service.write(text: "# Belongs To A\n", to: "a.md", expectedHash: nil) { _ in
                staleWriteReplyFired = true
            }
            service.setVault(vaultB)
            releaseGate.signal()

            Check.equal(service.drain(timeout: 2.0), true)
            pumpMain(for: 0.1)

            Check.equal(
                try? String(contentsOf: vaultA.appendingPathComponent("a.md"), encoding: .utf8),
                "# Belongs To A\n",
                "write landed in its captured old vault"
            )
            Check.equal(
                FileManager.default.fileExists(atPath: vaultB.appendingPathComponent("a.md").path),
                false,
                "write never touched the new vault"
            )
            Check.equal(staleWriteReplyFired, false, "stale write reply dropped after vault switch")

            var titlesInB: [String: String]?
            service.titles(for: ["a.md"]) { titlesInB = $0 }
            Check.expect(waitOnMain(timeout: 2.0) { titlesInB != nil })
            Check.equal(titlesInB?["a.md"], nil, "old-session write did not pollute new vault's index")
            }
        }

        Check.test("write-then-delete and write-then-rename preserve serial write-lane ordering (56, 103, 222)") {
            MainActor.assumeIsolated {
            let vault = makeTempDir("pane-vs-order")
            let deleted = makeTempDir("pane-vs-del")
            let delURL = vault.appendingPathComponent("del.md")
            let oldURL = vault.appendingPathComponent("old.md")
            _ = try? VaultIO.write(text: "# Before\n", to: delURL, expectedHash: nil)
            _ = try? VaultIO.write(text: "# Before\n", to: oldURL, expectedHash: nil)

            let service = VaultService(vault: vault, deletedStore: deleted)
            var deleteOK = false
            var renameResult: VaultService.RenameResult?

            service.write(text: "# Latest Before Delete\n", to: "del.md", expectedHash: nil) { _ in }
            service.delete("del.md") { deleteOK = $0 != nil }

            service.write(text: "# Latest Before Rename\n", to: "old.md", expectedHash: nil) { _ in }
            service.rename("old.md", to: "new.md", text: "# Latest Before Rename\n") { renameResult = $0 }

            Check.equal(service.drain(timeout: 2.0), true)
            Check.expect(waitOnMain(timeout: 2.0) { deleteOK && renameResult != nil })

            Check.equal(FileManager.default.fileExists(atPath: delURL.path), false, "deleted note left vault")
            let kept = RecentlyDeleted.list(in: deleted)
            Check.equal(kept.count, 1)
            if let first = kept.first {
                Check.equal(
                    try? String(contentsOf: deleted.appendingPathComponent(first.storedName), encoding: .utf8),
                    "# Latest Before Delete\n",
                    "Recently Deleted received the post-flush text (56)"
                )
            }

            if case .renamed(let moved)? = renameResult {
                Check.equal(moved, "new.md")
            } else {
                Check.expect(false, "expected rename to succeed, got \(String(describing: renameResult))")
            }
            Check.equal(FileManager.default.fileExists(atPath: oldURL.path), false)
            Check.equal(
                try? String(contentsOf: vault.appendingPathComponent("new.md"), encoding: .utf8),
                "# Latest Before Rename\n",
                "renamed file holds the post-flush text (103)"
            )
            }
        }

        Check.test("moveNotes stops without touching either folder when pending-write drain times out or fails (140, 222)") {
            let source = makeTempDir("pane-move-src")
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("pane-move-dst-\(UUID().uuidString)")
            let noteURL = source.appendingPathComponent("keep.md")
            _ = try? VaultIO.write(text: "# Stay Put\n", to: noteURL, expectedHash: nil)

            var timedOutError: (any Error)?
            do {
                try VaultLifecycle.moveNotes(from: source, to: dest, drainBeforeMove: { .timedOut })
            } catch {
                timedOutError = error
            }
            Check.equal(timedOutError as? VaultLifecycle.MoveError, .pendingWritesTimedOut)
            Check.equal(FileManager.default.fileExists(atPath: dest.path), false, "destination not created on timed-out drain")

            var failedError: (any Error)?
            do {
                try VaultLifecycle.moveNotes(from: source, to: dest, drainBeforeMove: { .failed })
            } catch {
                failedError = error
            }
            Check.equal(failedError as? VaultLifecycle.MoveError, .pendingWriteFailed)
            Check.equal(FileManager.default.fileExists(atPath: dest.path), false, "destination not created on failed save")
            Check.equal(FileManager.default.fileExists(atPath: noteURL.path), true, "source note untouched")
            Check.equal(try? String(contentsOf: noteURL, encoding: .utf8), "# Stay Put\n")
        }

        Check.test("moveNotes carries an in-flight write to the new folder while a search runs (140, 222)") {
            let source = makeTempDir("pane-move-ok-src")
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("pane-move-ok-dst-\(UUID().uuidString)")
            let deleted = makeTempDir("pane-move-ok-del")
            let noteURL = source.appendingPathComponent("note.md")
            _ = try? VaultIO.write(text: "# Stale\n", to: noteURL, expectedHash: nil)

            let scanEntered = DispatchSemaphore(value: 0)
            let releaseScan = DispatchSemaphore(value: 0)

            let service = VaultService(
                vault: source,
                deletedStore: deleted,
                availabilityOf: { url in
                    if url.lastPathComponent == "note.md" {
                        scanEntered.signal()
                        _ = releaseScan.wait(timeout: .now() + 5)
                    }
                    return VaultIO.availability(of: url)
                }
            )

            service.rows(query: "miss", state: AppState(), current: nil, refresh: true) { _ in }
            Check.expect(scanEntered.wait(timeout: .now() + 2) == .success, "search blocked indexQueue")

            service.write(text: "# Fresh In Debounce\n", to: "note.md", expectedHash: nil) { _ in }

            var threw: (any Error)?
            do {
                try VaultLifecycle.moveNotes(
                    from: source,
                    to: dest,
                    drainBeforeMove: { service.drain(timeout: 0.5) ? .drained : .timedOut }
                )
            } catch {
                threw = error
            }

            Check.expect(threw == nil, "moveNotes succeeded while search was blocked: \(String(describing: threw))")
            Check.equal(
                try? String(contentsOf: dest.appendingPathComponent("note.md"), encoding: .utf8),
                "# Fresh In Debounce\n",
                "moved note holds the in-debounce edit"
            )
            Check.equal(
                ((try? VaultIO.listNotes(in: source)) ?? []).isEmpty,
                true,
                "old vault is empty with no resurrected file"
            )

            releaseScan.signal()
            _ = service.setVault(dest)
            pumpMain(for: 0.05)
        }

        Check.test("titles(for:) resolves pinned titles immediately after a vault switch reset (222, 223)") {
            MainActor.assumeIsolated {
            let vaultA = makeTempDir("pane-vs-ta")
            let vaultB = makeTempDir("pane-vs-tb")
            let deleted = makeTempDir("pane-vs-del")
            _ = try? VaultIO.write(text: "# Old Title\n", to: vaultA.appendingPathComponent("a.md"), expectedHash: nil)
            _ = try? VaultIO.write(text: "# Pinned After Move\nbody\n", to: vaultB.appendingPathComponent("pin.md"), expectedHash: nil)

            let service = VaultService(vault: vaultA, deletedStore: deleted)
            service.setVault(vaultB)

            var titles: [String: String]?
            service.titles(for: ["pin.md"]) { titles = $0 }
            Check.expect(waitOnMain(timeout: 2.0) { titles != nil }, "titles resolved")
            Check.equal(titles?["pin.md"], "Pinned After Move", "pinned note keeps title without full scan")
            Check.equal(titles?["a.md"], nil, "old vault title cleared")
            }
        }

        Check.test("deletedRows answers while a vault search is blocked on indexQueue (222)") {
            MainActor.assumeIsolated {
            let vault = makeTempDir("pane-vs-dr")
            let deleted = makeTempDir("pane-vs-dr-del")
            _ = try? VaultIO.write(text: "# Active\n", to: vault.appendingPathComponent("active.md"), expectedHash: nil)
            _ = try? RecentlyDeleted.keep("# Kept Deleted\nbody\n", as: "gone.md", into: deleted)

            let scanEntered = DispatchSemaphore(value: 0)
            let releaseScan = DispatchSemaphore(value: 0)
            let service = VaultService(
                vault: vault,
                deletedStore: deleted,
                availabilityOf: { url in
                    if url.lastPathComponent == "active.md" {
                        scanEntered.signal()
                        _ = releaseScan.wait(timeout: .now() + 5)
                    }
                    return VaultIO.availability(of: url)
                }
            )

            service.rows(query: "miss", state: AppState(), current: nil, refresh: true) { _ in }
            Check.expect(scanEntered.wait(timeout: .now() + 2) == .success, "indexQueue blocked")

            var rows: [SwitcherRow]?
            service.deletedRows { rows = $0 }
            Check.expect(waitOnMain(timeout: 1.0) { rows != nil }, "deletedRows did not stall behind vault search")
            Check.equal(rows?.count, 1)
            Check.equal(rows?.first?.title, "Kept Deleted")

            releaseScan.signal()
            pumpMain(for: 0.05)
            }
        }

        Check.test("findRenamed runs off writeQueue so a bulk candidate scan never stalls saves or drain (222)") {
            MainActor.assumeIsolated {
            let vault = makeTempDir("pane-vs-findren")
            let deleted = makeTempDir("pane-vs-findren-del")
            let candURL = vault.appendingPathComponent("moved.md")
            let activeURL = vault.appendingPathComponent("active.md")
            _ = try? VaultIO.write(text: "# Moved Content\n", to: candURL, expectedHash: nil)
            _ = try? VaultIO.write(text: "# Active\n", to: activeURL, expectedHash: nil)
            let movedHash = ContentHash.of("# Moved Content\n")

            let scanEntered = DispatchSemaphore(value: 0)
            let releaseScan = DispatchSemaphore(value: 0)
            let once = OnceFlag()

            let service = VaultService(
                vault: vault,
                deletedStore: deleted,
                availabilityOf: { url in
                    if url.lastPathComponent == "moved.md", once.take() {
                        scanEntered.signal()
                        _ = releaseScan.wait(timeout: .now() + 5)
                    }
                    return VaultIO.availability(of: url)
                }
            )

            var probeResult: VaultService.RenameProbeResult?
            service.findRenamed(of: "gone.md", among: ["moved.md"], matching: movedHash) { result in
                probeResult = result
            }
            Check.expect(scanEntered.wait(timeout: .now() + 2) == .success, "findRenamed scanning candidates")

            let t0 = Date()
            service.write(text: "# Saved During Rename Scan\n", to: "active.md", expectedHash: nil) { _ in }
            let drained = service.drain(timeout: 0.5)
            let elapsed = Date().timeIntervalSince(t0)

            Check.equal(drained, true, "write lane drains immediately while findRenamed scans")
            Check.expect(elapsed < 0.3, "drain took \(elapsed)s")
            Check.equal(probeResult, nil, "findRenamed still blocked")
            Check.equal(
                try? String(contentsOf: activeURL, encoding: .utf8),
                "# Saved During Rename Scan\n"
            )

            releaseScan.signal()
            Check.expect(waitOnMain(timeout: 2.0) { probeResult != nil }, "findRenamed finishes after release")
            Check.equal(probeResult, .renamed("moved.md"))
            }
        }

        Check.test("findRenamed returns .originalPresent if a concurrent write recreates the file during scan (222)") {
            MainActor.assumeIsolated {
            let vault = makeTempDir("pane-vs-findren-race")
            let deleted = makeTempDir("pane-vs-findren-race-del")
            let copyURL = vault.appendingPathComponent("copy.md")
            _ = try? VaultIO.write(text: "# Original\n", to: copyURL, expectedHash: nil)
            let originalHash = ContentHash.of("# Original\n")

            let scanEntered = DispatchSemaphore(value: 0)
            let releaseScan = DispatchSemaphore(value: 0)
            let once = OnceFlag()

            let service = VaultService(
                vault: vault,
                deletedStore: deleted,
                availabilityOf: { url in
                    if url.lastPathComponent == "copy.md", once.take() {
                        scanEntered.signal()
                        _ = releaseScan.wait(timeout: .now() + 5)
                    }
                    return VaultIO.availability(of: url)
                }
            )

            var probeResult: VaultService.RenameProbeResult?
            service.findRenamed(of: "orig.md", among: ["copy.md"], matching: originalHash) { result in
                probeResult = result
            }
            Check.expect(scanEntered.wait(timeout: .now() + 2) == .success, "scan paused mid-candidates")

            // Concurrent save recreates orig.md on writeQueue before scanQueue finishes.
            service.write(text: "# Recreated Newer Edit\n", to: "orig.md", expectedHash: nil) { _ in }
            Check.equal(service.drain(timeout: 1.0), true)

            releaseScan.signal()
            Check.expect(waitOnMain(timeout: 2.0) { probeResult != nil }, "findRenamed revalidated")
            Check.equal(probeResult, .originalPresent, "stale scan neither repoints nor triggers missing")
            }
        }

        Check.test("deferred delete after a held write preserves undone V0 in Recently Deleted via WriteGate (56, 222)") {
            MainActor.assumeIsolated {
            let vault = makeTempDir("pane-vs-defdel")
            let deleted = makeTempDir("pane-vs-defdel-store")
            let gateURL = vault.appendingPathComponent("gate.md")
            let noteURL = vault.appendingPathComponent("note.md")
            _ = try? VaultIO.write(text: "# Gate\n", to: gateURL, expectedHash: nil)
            let v0Hash = ContentHash.of("# V0\n")
            _ = try? VaultIO.write(text: "# V0\n", to: noteURL, expectedHash: nil)

            let gateEntered = DispatchSemaphore(value: 0)
            let releaseGate = DispatchSemaphore(value: 0)

            let service = VaultService(
                vault: vault,
                deletedStore: deleted,
                availabilityOf: { url in
                    if url.lastPathComponent == "gate.md" {
                        gateEntered.signal()
                        _ = releaseGate.wait(timeout: .now() + 5)
                    }
                    return VaultIO.availability(of: url)
                }
            )

            // Hold writeQueue behind gate.md so V1 is in flight when user undoes back to V0 and presses ⌃X.
            service.load("gate.md") { _ in }
            Check.expect(gateEntered.wait(timeout: .now() + 2) == .success, "write lane held")

            var gate = WriteGate()
            let firstAction = gate.requestWrite(filename: "note.md", text: "# V1\n", baselineHash: v0Hash)
            Check.equal(firstAction, .write(filename: "note.md", text: "# V1\n", expectedHash: v0Hash))
            Check.equal(
                gate.requestDelete(filename: "note.md", isCurrent: true, bufferText: "# V0", baselineHash: v0Hash),
                nil
            )

            var deleteOK = false
            service.write(text: "# V1\n", to: "note.md", expectedHash: v0Hash) { result in
                guard case .written(let h1) = result else { return }
                let s1 = gate.finishWrite(filename: "note.md", currentFilename: "note.md", outcome: .written(hash: h1))
                if case .writeForDelete(let target, let text, let expected)? = s1.actions.first {
                    service.write(text: text, to: target, expectedHash: expected) { r2 in
                        guard case .written(let h2) = r2 else { return }
                        let s2 = gate.finishWrite(filename: target, currentFilename: target, outcome: .written(hash: h2))
                        if case .delete(let delTarget)? = s2.actions.first {
                            service.delete(delTarget) { deleteOK = $0 != nil }
                        }
                    }
                }
            }
            releaseGate.signal()

            // Three drain passes mirror PaneController.flushAndDrain across V1 -> V0 -> delete.
            Check.equal(service.drain(timeout: 1.0), true)
            Check.equal(service.drain(timeout: 1.0), true)
            Check.equal(service.drain(timeout: 1.0), true)
            Check.equal(deleteOK, true, "deferred delete completed synchronously inside drain")
            Check.equal(FileManager.default.fileExists(atPath: noteURL.path), false)
            let kept = RecentlyDeleted.list(in: deleted)
            Check.equal(kept.count, 1)
            if let first = kept.first {
                Check.equal(
                    try? String(contentsOf: deleted.appendingPathComponent(first.storedName), encoding: .utf8),
                    "# V0\n",
                    "Recently Deleted received the undone V0 captured at ⌃X, not in-flight V1"
                )
            }
            }
        }

        Check.test("createExclusive retries with suffix on collision and propagates listing errors (222)") {
            let vault = makeTempDir("pane-vs-create-excl")
            let fixedDate = Date(timeIntervalSince1970: 1_786_000_000)
            let expectedFirst = NoteFilename.unique(title: "Collision", date: fixedDate, existing: [])
            let existingURL = vault.appendingPathComponent(expectedFirst)
            _ = try? VaultIO.write(text: "# Peer Version\n", to: existingURL, expectedHash: nil)

            // Simulate a sync peer creating `expectedFirst` between `listNotes` and create by
            // passing an empty `knownExisting` snapshot.
            let created = try? VaultIO.createExclusive(
                text: "# Collision\nRecovered Version\n",
                in: vault,
                now: fixedDate,
                knownExisting: []
            )
            Check.expect(created != nil, "createExclusive succeeded with suffixed name")
            if let created {
                Check.expect(created.filename != expectedFirst, "colliding filename was not overwritten")
                Check.expect(created.filename.hasSuffix("-2.md"), "picked -2 suffix: \(created.filename)")
                Check.equal(
                    try? String(contentsOf: existingURL, encoding: .utf8),
                    "# Peer Version\n",
                    "existing peer file untouched"
                )
                Check.equal(
                    try? String(contentsOf: vault.appendingPathComponent(created.filename), encoding: .utf8),
                    "# Collision\nRecovered Version\n",
                    "new note written exclusively"
                )
            }

            // Unreadable/missing directory must throw instead of silently treating listing as empty.
            let missingDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("pane-vs-missing-\(UUID().uuidString)")
            var threw = false
            do {
                _ = try VaultIO.createExclusive(text: "# Missing\n", in: missingDir, now: fixedDate)
            } catch {
                threw = true
            }
            Check.equal(threw, true, "directory listing error propagated")
        }

        Check.test("reopening a note after a failed deferred delete saves newer edits instead of archiving older text (222)") {
            MainActor.assumeIsolated {
            let vault = makeTempDir("pane-vs-reopen-failed-del")
            let deleted = makeTempDir("pane-vs-reopen-failed-del-store")
            let noteURL = vault.appendingPathComponent("note.md")
            let v0Hash = ContentHash.of("# V0\n")
            _ = try? VaultIO.write(text: "# V0\n", to: noteURL, expectedHash: nil)

            // Simulate a failed deferred delete retaining `# V1` after the pane switched away.
            var gate = WriteGate()
            _ = gate.requestDelete(filename: "note.md", isCurrent: true, bufferText: "# V1", baselineHash: v0Hash)
            _ = gate.finishWrite(filename: "note.md", currentFilename: nil, outcome: .failed)

            let service = VaultService(vault: vault, deletedStore: deleted)

            // Reopen `note.md`: load disk bytes and reconcile through WriteGate.
            var loaded: VaultService.LoadResult?
            service.load("note.md") { loaded = $0 }
            Check.expect(waitOnMain(timeout: 2.0) { loaded != nil })
            guard case .loaded(let diskText, let diskHash)? = loaded else {
                Check.expect(false, "expected note.md to load")
                return
            }

            let reconciled = gate.reconcileReopened(filename: "note.md", diskText: diskText, diskHash: diskHash)
            Check.equal(reconciled.text, "# V1")
            Check.equal(reconciled.needsFlush, true)

            // User types `# V3 New` inside the debounce interval and quits (immediate flush + drain).
            var writeOutcome: VaultService.WriteResult?
            service.write(text: "# V3 New", to: "note.md", expectedHash: reconciled.baselineHash) { writeOutcome = $0 }
            Check.equal(service.drain(timeout: 1.0), true)

            if case .written? = writeOutcome {} else {
                Check.expect(false, "expected newer edit to write, got \(String(describing: writeOutcome))")
            }
            Check.equal(FileManager.default.fileExists(atPath: noteURL.path), true, "reopened note stays in vault")
            Check.equal(
                try? String(contentsOf: noteURL, encoding: .utf8),
                "# V3 New\n",
                "newer buffer saved instead of archiving stale failed snapshot"
            )
            Check.equal(RecentlyDeleted.list(in: deleted).isEmpty, true, "nothing archived to Recently Deleted")
            }
        }

        Check.test("present() lists note filenames without reading bodies or probing availability (223)") {
            MainActor.assumeIsolated {
            let vault = makeTempDir("pane-vs-present-fast")
            let deleted = makeTempDir("pane-vs-present-fast-del")
            for i in 0..<5 {
                _ = try? VaultIO.write(
                    text: "# Note \(i)\nbody \(i)\n",
                    to: vault.appendingPathComponent("note-\(i).md"),
                    expectedHash: nil
                )
            }
            try? Data("ignored".utf8).write(to: vault.appendingPathComponent(".hidden.md"))
            try? Data("ignored".utf8).write(to: vault.appendingPathComponent("readme.txt"))

            let probes = OSAllocatedUnfairLock(initialState: 0)
            let service = VaultService(
                vault: vault,
                deletedStore: deleted,
                availabilityOf: { url in
                    probes.withLock { $0 += 1 }
                    return VaultIO.availability(of: url)
                }
            )

            var names: Set<String>?
            service.present { names = $0 }
            Check.expect(waitOnMain(timeout: 2.0) { names != nil }, "present completed")
            Check.equal(names, Set((0..<5).map { "note-\($0).md" }))
            Check.equal(probes.withLock { $0 }, 0, "present() must not stat/read note bodies")
            }
        }

        Check.test("menu titles return only the requested pinned notes without scanning the vault (223)") {
            MainActor.assumeIsolated {
            let vault = makeTempDir("pane-vs-pin-titles")
            let deleted = makeTempDir("pane-vs-pin-titles-del")
            for i in 0..<5 {
                _ = try? VaultIO.write(
                    text: "# Note \(i)\nbody\n",
                    to: vault.appendingPathComponent("n\(i).md"),
                    expectedHash: nil
                )
            }
            _ = try? VaultIO.write(
                text: "# Pinned One\nbody\n",
                to: vault.appendingPathComponent("pin.md"),
                expectedHash: nil
            )

            let probes = OSAllocatedUnfairLock(initialState: [String]())
            let service = VaultService(
                vault: vault,
                deletedStore: deleted,
                availabilityOf: { url in
                    probes.withLock { $0.append(url.lastPathComponent) }
                    return VaultIO.availability(of: url)
                }
            )

            // 1. Before index exists: asking for one pinned note probes only that file.
            var pinOnly: [String: String]?
            service.titles(for: ["pin.md"]) { pinOnly = $0 }
            Check.expect(waitOnMain(timeout: 2.0) { pinOnly != nil })
            Check.equal(pinOnly, ["pin.md": "Pinned One"])
            Check.equal(probes.withLock { $0 }, ["pin.md"], "only pinned file read on startup")

            // 2. Even after the full index is warm, asking for pinned titles returns ONLY pinned notes.
            var warmed = false
            service.rows(query: "", state: AppState(), current: nil, refresh: true) { _ in warmed = true }
            Check.expect(waitOnMain(timeout: 2.0) { warmed })

            var afterWarm: [String: String]?
            service.titles(for: ["pin.md"]) { afterWarm = $0 }
            Check.expect(waitOnMain(timeout: 2.0) { afterWarm != nil })
            Check.equal(afterWarm, ["pin.md": "Pinned One"], "no unrequested vault titles in menu map")

            // 3. Refreshing a changed pinned note picks up its new disk title without full scan.
            _ = try? VaultIO.write(
                text: "# Pinned Renamed\nbody\n",
                to: vault.appendingPathComponent("pin.md"),
                expectedHash: nil
            )
            var refreshed: [String: String]?
            service.titles(for: ["pin.md"], refreshing: ["pin.md"]) { refreshed = $0 }
            Check.expect(waitOnMain(timeout: 2.0) { refreshed != nil })
            Check.equal(refreshed, ["pin.md": "Pinned Renamed"], "changed pinned title refreshes from disk")

            var empty: [String: String]?
            service.titles(for: []) { empty = $0 }
            Check.expect(waitOnMain(timeout: 2.0) { empty != nil })
            Check.equal(empty, [:], "zero pins returns empty map")
            }
        }

        Check.test("mostRecentFilename picks top note across all sort modes without reading bodies (223)") {
            MainActor.assumeIsolated {
            let vault = makeTempDir("pane-vs-most-recent")
            let deleted = makeTempDir("pane-vs-most-recent-del")
            let oldCreated = "2026-01-05-0900-old.md"
            let midCreated = "2026-06-10-1200-mid.md"
            let newCreated = "2026-11-20-1500-new.md"

            for (name, mtime) in [
                (oldCreated, Date(timeIntervalSince1970: 1_795_000_300)), // newest mtime
                (midCreated, Date(timeIntervalSince1970: 1_795_000_200)),
                (newCreated, Date(timeIntervalSince1970: 1_795_000_100)), // newest creation timestamp
            ] {
                let u = vault.appendingPathComponent(name)
                _ = try? VaultIO.write(text: "# \(name)\n", to: u, expectedHash: nil)
                try? FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: u.path)
            }

            let probes = OSAllocatedUnfairLock(initialState: 0)
            let service = VaultService(
                vault: vault,
                deletedStore: deleted,
                availabilityOf: { url in
                    probes.withLock { $0 += 1 }
                    return VaultIO.availability(of: url)
                }
            )

            var state = AppState()
            state.notes[midCreated] = NoteState(lastOpened: Date(timeIntervalSince1970: 1_795_000_999))

            @MainActor
            func top(_ order: Settings.NoteOrder, _ st: AppState) -> String? {
                var got: String??
                service.mostRecentFilename(state: st, order: order) { got = $0 }
                Check.expect(waitOnMain(timeout: 2.0) { got != nil })
                return got ?? nil
            }

            Check.equal(top(.modified, state), oldCreated, "modified picks newest mtime")
            Check.equal(top(.opened, state), midCreated, "opened picks newest max(mtime, lastOpened)")
            Check.equal(top(.created, state), newCreated, "created picks newest filename timestamp")

            state.notes[newCreated] = NoteState(isPinned: true)
            Check.equal(top(.modified, state), newCreated, "pinned note outranks newer unpinned note")
            Check.equal(probes.withLock { $0 }, 0, "mostRecentFilename never probes availability or reads bodies")

            let emptyVault = makeTempDir("pane-vs-most-recent-empty")
            _ = service.setVault(emptyVault)
            Check.equal(top(.modified, AppState()), nil, "empty vault returns nil")
            }
        }

        Check.test("queryNotes skips disk refresh on keystrokes, drops superseded generations, and pages frozen results (225)") {
            MainActor.assumeIsolated {
            let vault = makeTempDir("pane-vs-d6")
            let deleted = makeTempDir("pane-vs-d6-del")
            for i in 0..<12 {
                _ = try? VaultIO.write(
                    text: "# Note \(i)\n\nsharedterm item \(i)\n",
                    to: vault.appendingPathComponent(String(format: "2026-12-06-%04d-n%02d.md", i, i)),
                    expectedHash: nil
                )
            }

            let probes = OSAllocatedUnfairLock(initialState: 0)
            let gateEnabled = OSAllocatedUnfairLock(initialState: false)
            let scanEntered = DispatchSemaphore(value: 0)
            let releaseScan = DispatchSemaphore(value: 0)

            let service = VaultService(
                vault: vault,
                deletedStore: deleted,
                availabilityOf: { url in
                    probes.withLock { $0 += 1 }
                    if gateEnabled.withLock({ $0 }), url.lastPathComponent.hasSuffix("n00.md") {
                        gateEnabled.withLock { $0 = false }
                        scanEntered.signal()
                        _ = releaseScan.wait(timeout: .now() + 5)
                    }
                    return VaultIO.availability(of: url)
                }
            )

            // 1. Opening ⌘P refreshes once and returns the first page (pageSize = 5 for test).
            var openPage: NoteIndex.Page?
            service.queryNotes(query: "", generation: 1, state: AppState(), current: nil, refresh: true, pageSize: 5) {
                openPage = $0
            }
            Check.expect(waitOnMain(timeout: 2.0) { openPage != nil })
            Check.equal(openPage?.rows.count, 5)
            Check.equal(openPage?.totalNotes, 12)
            Check.equal(openPage?.hasMore, true)
            let probesAfterOpen = probes.withLock { $0 }
            Check.equal(probesAfterOpen, 12)

            // 2. Paging slices page 2 without touching disk, and stale generation page requests are dropped.
            var page2: NoteIndex.Page?
            var stalePageFired = false
            service.nextNotesPage(generation: 99, offset: 5, pageSize: 5) { _ in stalePageFired = true }
            service.nextNotesPage(generation: 1, offset: 5, pageSize: 5) { page2 = $0 }
            Check.expect(waitOnMain(timeout: 2.0) { page2 != nil })
            Check.equal(page2?.rows.count, 5)
            Check.equal(page2?.offset, 5)
            Check.equal(page2?.hasMore, true)
            Check.equal(stalePageFired, false)
            Check.equal(probes.withLock { $0 }, probesAfterOpen, "paging does not stat disk")

            // 3. Keystroke query (`refresh: false`) does ZERO disk stats.
            var searchPage: NoteIndex.Page?
            service.queryNotes(query: "sharedterm", generation: 2, state: AppState(), current: nil, refresh: false, pageSize: 5) {
                searchPage = $0
            }
            Check.expect(waitOnMain(timeout: 2.0) { searchPage != nil })
            Check.equal(searchPage?.rows.count, 5, "capped at pageSize")
            Check.equal(searchPage?.totalMatches, 12, "carries exact totalMatches")
            Check.equal(searchPage?.hasMore, false)
            Check.equal(probes.withLock { $0 }, probesAfterOpen, "keystroke query never refreshes disk")

            // 4. Superseded generation is dropped while older refresh is blocked on indexQueue.
            gateEnabled.withLock { $0 = true }
            var gen3Fired = false
            var gen4Page: NoteIndex.Page?
            service.queryNotes(query: "sharedterm", generation: 3, state: AppState(), current: nil, refresh: true, pageSize: 5) { _ in
                gen3Fired = true
            }
            Check.expect(scanEntered.wait(timeout: .now() + 2) == .success, "gen 3 blocked on indexQueue")
            service.queryNotes(query: "item 11", generation: 4, state: AppState(), current: nil, refresh: false, pageSize: 5) {
                gen4Page = $0
            }
            releaseScan.signal()
            Check.expect(waitOnMain(timeout: 2.0) { gen4Page != nil }, "latest generation 4 delivered")
            pumpMain(for: 0.05)
            Check.equal(gen3Fired, false, "superseded generation 3 dropped")
            Check.equal(gen4Page?.generation, 4)
            Check.equal(gen4Page?.totalMatches, 1)

            // 5. invalidateQueries drops an in-flight query (switcher closed).
            gateEnabled.withLock { $0 = true }
            var gen5Fired = false
            service.queryNotes(query: "", generation: 5, state: AppState(), current: nil, refresh: true, pageSize: 5) { _ in
                gen5Fired = true
            }
            Check.expect(scanEntered.wait(timeout: .now() + 2) == .success, "gen 5 started")
            service.invalidateQueries()
            releaseScan.signal()
            pumpMain(for: 0.1)
            Check.equal(gen5Fired, false, "invalidated query reply dropped")
            }
        }
    }
}
