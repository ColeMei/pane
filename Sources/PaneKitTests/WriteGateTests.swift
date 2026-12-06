import Foundation
import PaneKit

func runWriteGateTests() {
    Check.suite("WriteGate") {
        let h0 = WriteGate.normalizedHash(of: "# V0")
        let h1 = WriteGate.normalizedHash(of: "# V1")
        let h2 = WriteGate.normalizedHash(of: "# V2")
        let hRemote = WriteGate.normalizedHash(of: "# Remote")

        Check.test("hasNonWhitespace matches trimming semantics without bridging (222)") {
            Check.equal(WriteGate.hasNonWhitespace(""), false)
            Check.equal(WriteGate.hasNonWhitespace("   \t\n\r\n  "), false)
            Check.equal(WriteGate.hasNonWhitespace("a"), true)
            Check.equal(WriteGate.hasNonWhitespace("\n  雪\n"), true)
        }

        Check.test("queued write during held V1 saves V2 after Cmd-N departure and handles Cmd-Z undo-to-baseline (222)") {
            var gate = WriteGate()
            // Clean buffer does not write.
            Check.equal(gate.requestWrite(filename: "a.md", text: "# V0", baselineHash: h0), nil)

            // V1 starts writing.
            Check.equal(
                gate.requestWrite(filename: "a.md", text: "# V1", baselineHash: h0),
                .write(filename: "a.md", text: "# V1", expectedHash: h0)
            )
            Check.equal(gate.isWriting, true)

            // User types V2 and presses ⌘N (departed: currentFilename is now nil).
            Check.equal(gate.requestWrite(filename: "a.md", text: "# V2", baselineHash: h0), nil)
            let step1 = gate.finishWrite(filename: "a.md", currentFilename: nil, outcome: .written(hash: h1))
            Check.equal(
                step1.actions,
                [.write(filename: "a.md", text: "# V2", expectedHash: h1)],
                "departed V2 writes with V1's returned hash"
            )
            let step2 = gate.finishWrite(filename: "a.md", currentFilename: nil, outcome: .written(hash: h2))
            Check.equal(step2.actions, [])
            Check.equal(gate.hasActiveWork, false)

            // Undo back to pre-write baseline (H0) while V1 is in flight still flushes V0 over V1.
            Check.equal(
                gate.requestWrite(filename: "a.md", text: "# V1", baselineHash: h0),
                .write(filename: "a.md", text: "# V1", expectedHash: h0)
            )
            Check.equal(gate.requestWrite(filename: "a.md", text: "# V0", baselineHash: h0), nil)
            let undoStep = gate.finishWrite(filename: "a.md", currentFilename: "a.md", outcome: .written(hash: h1))
            Check.equal(
                undoStep.actions,
                [.write(filename: "a.md", text: "# V0", expectedHash: h1)],
                "⌘Z back to H0 writes V0 once V1 advances disk to H1"
            )
            _ = gate.finishWrite(filename: "a.md", currentFilename: "a.md", outcome: .written(hash: h0))
            Check.equal(gate.hasActiveWork, false)

            // Redundant flush matching V1's completed hash skips a second write.
            Check.equal(
                gate.requestWrite(filename: "a.md", text: "# V1", baselineHash: h0),
                .write(filename: "a.md", text: "# V1", expectedHash: h0)
            )
            Check.equal(gate.requestWrite(filename: "a.md", text: "# V1", baselineHash: h0), nil)
            let noop = gate.finishWrite(filename: "a.md", currentFilename: "a.md", outcome: .written(hash: h1))
            Check.equal(noop.actions, [], "matching hash produces no redundant write")
        }

        Check.test("deferred delete preserves V2 after Cmd-N, undone V0, conflict sibling, and aborts on failure (56, 222)") {
            // Dirty current note deleted while idle writes before deleting.
            var gate = WriteGate()
            Check.equal(
                gate.requestDelete(filename: "a.md", isCurrent: true, bufferText: "# V1", baselineHash: h0),
                .writeForDelete(filename: "a.md", text: "# V1", expectedHash: h0)
            )
            Check.equal(gate.isDeleting("a.md"), true)
            let delStep = gate.finishWrite(filename: "a.md", currentFilename: "a.md", outcome: .written(hash: h1))
            Check.equal(delStep.hadPendingDelete, true)
            Check.equal(delStep.actions, [.delete(filename: "a.md")])
            gate.finishDelete(filename: "a.md")
            Check.equal(gate.isDeleting("a.md"), false)

            // Held V1 + user types V2 + presses ⌃X + presses ⌘N: writes V2 then deletes.
            Check.equal(
                gate.requestWrite(filename: "a.md", text: "# V1", baselineHash: h0),
                .write(filename: "a.md", text: "# V1", expectedHash: h0)
            )
            Check.equal(
                gate.requestDelete(filename: "a.md", isCurrent: true, bufferText: "# V2", baselineHash: h0),
                nil
            )
            let afterV1 = gate.finishWrite(filename: "a.md", currentFilename: nil, outcome: .written(hash: h1))
            Check.equal(afterV1.actions, [.writeForDelete(filename: "a.md", text: "# V2", expectedHash: h1)])
            let afterV2 = gate.finishWrite(filename: "a.md", currentFilename: nil, outcome: .written(hash: h2))
            Check.equal(afterV2.actions, [.delete(filename: "a.md")])
            gate.finishDelete(filename: "a.md")

            // Held V1 conflicted to sibling: deferred delete follows and deletes the sibling.
            Check.equal(
                gate.requestWrite(filename: "a.md", text: "# V1", baselineHash: h0),
                .write(filename: "a.md", text: "# V1", expectedHash: h0)
            )
            Check.equal(
                gate.requestDelete(filename: "a.md", isCurrent: true, bufferText: "# V2", baselineHash: h0),
                nil
            )
            let conflictStep = gate.finishWrite(
                filename: "a.md",
                currentFilename: "a.md",
                outcome: .conflicted(sibling: "a-conflict.md", hash: h1)
            )
            Check.equal(gate.isDeleting("a.md"), false)
            Check.equal(gate.isDeleting("a-conflict.md"), true)
            Check.equal(
                conflictStep.actions,
                [.writeForDelete(filename: "a-conflict.md", text: "# V2", expectedHash: h1)]
            )
            let conflictDone = gate.finishWrite(
                filename: "a-conflict.md",
                currentFilename: "a-conflict.md",
                outcome: .written(hash: h2)
            )
            Check.equal(conflictDone.actions, [.delete(filename: "a-conflict.md")])
            gate.finishDelete(filename: "a-conflict.md")

            // Held write failed after departing via ⌘N: aborts delete and retains snapshot for drain/recovery.
            Check.equal(
                gate.requestWrite(filename: "a.md", text: "# V1", baselineHash: h0),
                .write(filename: "a.md", text: "# V1", expectedHash: h0)
            )
            Check.equal(
                gate.requestDelete(filename: "a.md", isCurrent: true, bufferText: "# V2", baselineHash: h0),
                nil
            )
            let failedStep = gate.finishWrite(filename: "a.md", currentFilename: nil, outcome: .failed)
            Check.equal(failedStep.actions, [])
            Check.equal(gate.isDeleting("a.md"), false)
            Check.equal(
                gate.hasUnsavedChanges(currentFilename: nil, isDraft: true, bufferText: "", baselineHash: nil),
                true,
                "detached failed delete keeps hasUnsavedChanges true"
            )
        }

        Check.test("non-current delete from Cmd-P archives queued V2 instead of dropping it (56, 222)") {
            var gate = WriteGate()
            _ = gate.requestWrite(filename: "a.md", text: "# V1", baselineHash: h0)
            _ = gate.requestWrite(filename: "a.md", text: "# V2", baselineHash: h0)
            // User switched away, then pressed ⌃X on a.md from ⌘P.
            Check.equal(
                gate.requestDelete(filename: "a.md", isCurrent: false, bufferText: "", baselineHash: nil),
                nil
            )
            let s1 = gate.finishWrite(filename: "a.md", currentFilename: "b.md", outcome: .written(hash: h1))
            Check.equal(s1.actions, [.writeForDelete(filename: "a.md", text: "# V2", expectedHash: h1)])
            let s2 = gate.finishWrite(filename: "a.md", currentFilename: "b.md", outcome: .written(hash: h2))
            Check.equal(s2.actions, [.delete(filename: "a.md")])
            gate.finishDelete(filename: "a.md")
        }

        Check.test("manual rename defers behind pending writes and repoints across automatic renames (103, 222)") {
            var gate = WriteGate()
            _ = gate.requestWrite(filename: "old.md", text: "# V1", baselineHash: h0)
            _ = gate.requestWrite(filename: "old.md", text: "# V2", baselineHash: h0)
            Check.equal(gate.requestManualRename(filename: "old.md", to: "hand.md", text: "# V2"), nil)

            // Automatic rename updates queued write and deferred manual rename before V1 finishes.
            gate.repoint(from: "old.md", to: "auto.md")

            let s1 = gate.finishWrite(filename: "old.md", currentFilename: "auto.md", outcome: .written(hash: h1))
            Check.equal(s1.actions, [.write(filename: "auto.md", text: "# V2", expectedHash: h0)])
            let s2 = gate.finishWrite(filename: "auto.md", currentFilename: "auto.md", outcome: .written(hash: h2))
            Check.equal(s2.actions, [.rename(filename: "auto.md", to: "hand.md", text: "# V2")])

            // Gate hold blocks writes until the rename completes.
            gate.beginGateHold()
            Check.equal(gate.requestWrite(filename: "hand.md", text: "# V0", baselineHash: h2), nil)
            let afterHold = gate.endGateHold(currentFilename: "hand.md")
            Check.equal(afterHold, [.write(filename: "hand.md", text: "# V0", expectedHash: h2)])
        }

        Check.test("per-generation draft creation flushes departed tail edits, isolates draft B, and respects clears (222)") {
            var gate = WriteGate()
            let genA = gate.advanceDraftGeneration()
            Check.equal(gate.requestDraftCreation(text: "   \n"), .none)
            Check.equal(gate.requestDraftCreation(text: "# Draft A v1"), .create(generation: genA, text: "# Draft A v1"))

            // User types v2 into draft A while create is in flight, then starts draft B.
            Check.equal(gate.requestDraftCreation(text: "# Draft A v2"), .none)
            let genB = gate.advanceDraftGeneration()
            Check.equal(gate.requestDraftCreation(text: "# Draft B"), .create(generation: genB, text: "# Draft B"))

            // Draft A finishes after user moved to genB -> emits writeTail for v2.
            let aHash = WriteGate.normalizedHash(of: "# Draft A v1")
            let aDone = gate.finishDraftCreation(
                generation: genA, createdFilename: "a.md", createdHash: aHash, isStillDraft: true
            )
            if case .writeTail(let tailID, let filename, let text, let expected) = aDone {
                Check.equal(filename, "a.md")
                Check.equal(text, "# Draft A v2")
                Check.equal(expected, aHash)
                Check.equal(gate.hasActiveWork, true)
                gate.finishDetachedWrite(id: tailID, succeeded: true)
            } else {
                Check.expect(false, "expected writeTail for departed draft A, got \(aDone)")
            }

            // Draft B is still on screen -> adopts in place.
            let bDone = gate.finishDraftCreation(
                generation: genB,
                createdFilename: "b.md",
                createdHash: WriteGate.normalizedHash(of: "# Draft B"),
                isStillDraft: true
            )
            Check.equal(bDone, .adoptInPlace)

            // Clearing an in-flight draft and departing via ⌘N never recovers erased bytes on failure.
            let genC = gate.advanceDraftGeneration()
            Check.equal(gate.requestDraftCreation(text: "# Draft C"), .create(generation: genC, text: "# Draft C"))
            Check.equal(gate.requestDraftCreation(text: ""), .none, "clear updates in-flight draft")
            _ = gate.advanceDraftGeneration()
            _ = gate.finishDraftCreation(generation: genC, createdFilename: nil, createdHash: nil, isStillDraft: true)
            let snaps = gate.recoverySnapshots(
                currentFilename: nil, isDraft: true, bufferText: "", baselineHash: nil, caret: 0
            )
            Check.equal(snaps, [], "erased draft is not recovered after failure")
        }

        Check.test("reopen reconciliation preserves pre-failure baselineHash for conflict safety and honors in-flight writes (8, 222)") {
            var gate = WriteGate()
            // In-flight write wins over stale disk load.
            _ = gate.requestWrite(filename: "a.md", text: "# V2", baselineHash: h0)
            let midWrite = gate.reconcileReopened(filename: "a.md", diskText: "# V0\n", diskHash: h0)
            Check.equal(midWrite.text, "# V2")
            Check.equal(midWrite.baselineHash, h0)
            Check.equal(midWrite.needsFlush, false)
            _ = gate.finishWrite(filename: "a.md", currentFilename: nil, outcome: .failed)

            // Reopening after failed detached write keeps pre-failure baseline even if remote changed disk.
            let afterRemote = gate.reconcileReopened(filename: "a.md", diskText: "# Remote\n", diskHash: hRemote)
            Check.equal(afterRemote.text, "# V2")
            Check.equal(afterRemote.baselineHash, h0, "preserves pre-failure hash for decision 8 sibling")
            Check.equal(afterRemote.needsFlush, true)

            // Retained failed delete with no local edit vs its baseline adopts newer remote disk cleanly.
            _ = gate.requestWrite(filename: "b.md", text: "# V1", baselineHash: h0)
            _ = gate.requestDelete(filename: "b.md", isCurrent: true, bufferText: "# V0", baselineHash: h0)
            _ = gate.finishWrite(filename: "b.md", currentFilename: nil, outcome: .failed)
            let cleanRemote = gate.reconcileReopened(filename: "b.md", diskText: "# Remote\n", diskHash: hRemote)
            Check.equal(cleanRemote.text, "# Remote\n")
            Check.equal(cleanRemote.baselineHash, hRemote)
            Check.equal(cleanRemote.needsFlush, false)
        }

        Check.test("drain retries and cross-vault recovery deduplicate snapshots, retain existing-file clears, and strip filenames (222)") {
            var gate = WriteGate()
            // V1 fails while V2 (an intentional clear) is queued for departed a.md.
            _ = gate.requestWrite(filename: "a.md", text: "# V1", baselineHash: h0)
            _ = gate.requestWrite(filename: "a.md", text: "", baselineHash: h0)
            _ = gate.finishWrite(filename: "a.md", currentFilename: nil, outcome: .failed)

            // Same-vault drain retries the intentional clear on a.md rather than dropping it.
            let retry1 = gate.takeDrainRetries(currentFilename: nil)
            Check.equal(retry1.gateActions, [.write(filename: "a.md", text: "", expectedHash: h0)])
            Check.equal(retry1.draftCreates.isEmpty, true)
            _ = gate.finishWrite(filename: "a.md", currentFilename: nil, outcome: .failed)

            // Departed draft failure + failed write on b.md -> cross-vault recovery strips old filenames.
            _ = gate.requestWrite(filename: "b.md", text: "# B Edit", baselineHash: h0)
            _ = gate.finishWrite(filename: "b.md", currentFilename: nil, outcome: .failed)
            let gen = gate.advanceDraftGeneration()
            _ = gate.requestDraftCreation(text: "# Detached Draft")
            _ = gate.advanceDraftGeneration()
            _ = gate.finishDraftCreation(generation: gen, createdFilename: nil, createdHash: nil, isStillDraft: true)

            let snaps = gate.recoverySnapshots(
                currentFilename: nil, isDraft: true, bufferText: "# Active Draft", baselineHash: nil, caret: 7
            )
            Check.equal(snaps.map(\.text), ["# B Edit", "# Detached Draft", "# Active Draft"])
            Check.equal(snaps.allSatisfy { $0.sourceFilename == nil && $0.expectedHash == nil }, true)
            Check.equal(snaps.last?.caret, 7)

            // Detached create retry tracks completion and re-retains on failure.
            let retry2 = gate.takeDrainRetries(currentFilename: nil)
            Check.equal(retry2.draftCreates.count, 1)
            if let draft = retry2.draftCreates.first {
                gate.finishDetachedCreate(id: draft.id, succeeded: false)
                Check.equal(
                    gate.hasUnsavedChanges(currentFilename: nil, isDraft: true, bufferText: "", baselineHash: nil),
                    true
                )
            }

            // Externally deleted note clears queued writes, and reset wipes all state.
            gate.forgetExternallyDeleted("b.md")
            gate.reset()
            Check.equal(gate.hasActiveWork, false)
            Check.equal(
                gate.hasUnsavedChanges(currentFilename: nil, isDraft: true, bufferText: "", baselineHash: nil),
                false
            )
        }
    }
}
