import Foundation

/// Single-writer bookkeeping for one pane's writes, deferred deletes, draft creations, renames,
/// and cross-vault recovery snapshots (56, 103, 222).
///
/// Pure Foundation value type with no AppKit, WebKit, or queue references: `PaneController` feeds
/// events in and executes the returned actions against `VaultService`, while every transition is
/// tested deterministically in `WriteGateTests`.
public struct WriteGate: Sendable {

    public struct Snapshot: Equatable, Sendable {
        public var filename: String
        public var text: String
        public var hash: String
        public var diskHash: String?

        public init(filename: String, text: String, diskHash: String?) {
            self.filename = filename
            self.text = text
            self.hash = WriteGate.normalizedHash(of: text)
            self.diskHash = diskHash
        }
    }

    /// Snapshot of a note's bytes captured when the user deleted it while a write or rename was
    /// in flight (56, 222).
    public struct PendingDelete: Equatable, Sendable {
        public var filename: String
        public let text: String
        public let hash: String
        public var diskHash: String?

        public init(filename: String, text: String, diskHash: String?) {
            self.filename = filename
            self.text = text
            self.hash = WriteGate.normalizedHash(of: text)
            self.diskHash = diskHash
        }
    }

    /// Unsaved text retained after a detached write/delete/create failed, or collected for
    /// cross-vault missing-folder recovery (222).
    public struct RecoverySnapshot: Equatable, Sendable {
        public let sourceFilename: String?
        public let expectedHash: String?
        public let text: String
        public let caret: Int

        public init(
            sourceFilename: String? = nil,
            expectedHash: String? = nil,
            text: String,
            caret: Int = 0
        ) {
            self.sourceFilename = sourceFilename
            self.expectedHash = expectedHash
            self.text = text
            self.caret = caret
        }
    }

    public enum WriteOutcome: Equatable, Sendable {
        case written(hash: String)
        case conflicted(sibling: String, hash: String)
        case failed
    }

    public enum Action: Equatable, Sendable {
        case write(filename: String, text: String, expectedHash: String?)
        case writeForDelete(filename: String, text: String, expectedHash: String?)
        case delete(filename: String)
        case rename(filename: String, to: String, text: String)
    }

    public enum DraftCreationAction: Equatable, Sendable {
        case none
        case create(generation: Int, text: String)
    }

    public enum DraftCompletionAction: Equatable, Sendable {
        case adoptInPlace
        case writeTail(id: UUID, filename: String, text: String, expectedHash: String)
        case none
    }

    private struct ManualRename: Equatable, Sendable {
        var filename: String
        let newName: String
        let text: String
    }

    private struct DetachedWrite: Equatable, Sendable {
        let filename: String
        let text: String
        let expectedHash: String
    }

    // MARK: - State

    private var inFlightWrite: Snapshot?
    private var isHoldingGate = false
    private var queuedWrites: [Snapshot] = []
    private var deletingFilenames: Set<String> = []
    private var pendingDeletes: [PendingDelete] = []
    private var pendingManualRename: ManualRename?

    /// Incremented whenever the pane enters a new draft or adopts a note so each draft tracks its
    /// own creation independently (222).
    public private(set) var draftGeneration = 0
    private var materialisingDrafts: [Int: String] = [:]
    private var detachedWrites: [UUID: DetachedWrite] = [:]
    private var detachedCreates: [UUID: String] = [:]

    /// Retained failed snapshots for departed notes/drafts (`sourceFilename != nil` for existing
    /// notes, `nil` for uncreated drafts). Retried on drain or exported on missing-vault recovery.
    private var retainedFailures: [RecoverySnapshot] = []
    private var retainedFailedDeletes: [PendingDelete] = []

    public init() {}

    // MARK: - Pure helpers

    /// Zero-allocation equivalent of `!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty`.
    public static func hasNonWhitespace(_ text: String) -> Bool {
        text.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    public static func normalizedHash(of text: String) -> String {
        ContentHash.of(MarkdownDocument.normalizeTrailingNewline(text))
    }

    // MARK: - Queries

    public var isWriting: Bool { inFlightWrite != nil || isHoldingGate }

    public func isDeleting(_ filename: String) -> Bool {
        deletingFilenames.contains(filename)
    }

    public var hasDeletingInFlight: Bool { !deletingFilenames.isEmpty }

    public var hasPendingDeletes: Bool { !pendingDeletes.isEmpty }

    public var hasMaterialisingDrafts: Bool { !materialisingDrafts.isEmpty }

    /// True while any write, rename, delete, or draft create is active or queued.
    public var hasActiveWork: Bool {
        isWriting
            || !queuedWrites.isEmpty
            || !pendingDeletes.isEmpty
            || pendingManualRename != nil
            || !materialisingDrafts.isEmpty
            || !detachedWrites.isEmpty
            || !detachedCreates.isEmpty
    }

    public func hasUnsavedChanges(
        currentFilename: String?,
        isDraft: Bool,
        bufferText: String,
        baselineHash: String?
    ) -> Bool {
        if hasActiveWork || !retainedFailures.isEmpty || !retainedFailedDeletes.isEmpty {
            return true
        }
        if isDraft {
            return Self.hasNonWhitespace(bufferText)
        }
        guard let filename = currentFilename, !deletingFilenames.contains(filename) else {
            return false
        }
        return Self.normalizedHash(of: bufferText) != baselineHash
    }

    // MARK: - Writing and gate holds

    /// Requests a write for `filename`. Checks `isWriting` before comparing `bufferHash` to
    /// `baselineHash` so an undo back to the pre-write baseline (`⌘Z`) during a held write still
    /// queues and writes once the held write updates the disk hash (222).
    public mutating func requestWrite(
        filename: String,
        text: String,
        baselineHash: String?
    ) -> Action? {
        guard !deletingFilenames.contains(filename) else { return nil }
        let snapshot = Snapshot(filename: filename, text: text, diskHash: baselineHash)
        if isWriting {
            if let existing = queuedWrites.firstIndex(where: { $0.filename == filename }) {
                queuedWrites[existing] = snapshot
            } else {
                queuedWrites.append(snapshot)
            }
            return nil
        }
        guard snapshot.hash != baselineHash else { return nil }
        inFlightWrite = snapshot
        return .write(filename: filename, text: text, expectedHash: baselineHash)
    }

    /// Completes the active write (either normal or pre-delete) and returns the next actions.
    public mutating func finishWrite(
        filename: String,
        currentFilename: String?,
        outcome: WriteOutcome
    ) -> (actions: [Action], hadPendingDelete: Bool) {
        let completed = inFlightWrite
        inFlightWrite = nil

        switch outcome {
        case .written:
            break
        case .conflicted(let sibling, _):
            if pendingManualRename?.filename == filename { pendingManualRename = nil }
            if deletingFilenames.contains(filename) {
                deletingFilenames.remove(filename)
                deletingFilenames.insert(sibling)
            }
        case .failed:
            if pendingManualRename?.filename == filename { pendingManualRename = nil }
            let hasNewerQueued = queuedWrites.contains { $0.filename == filename }
            let hasPendingDelete = pendingDeletes.contains { $0.filename == filename }
            if let completed,
               filename != currentFilename,
               !hasNewerQueued,
               !hasPendingDelete {
                retainFailure(
                    filename: filename, expectedHash: completed.diskHash, text: completed.text
                )
            }
        }

        let hadPendingDelete = pendingDeletes.contains { $0.filename == filename }
        let actions = advanceAfterGateOpens(
            finishedFilename: filename,
            outcome: outcome,
            currentFilename: currentFilename
        )
        return (actions: actions, hadPendingDelete: hadPendingDelete)
    }

    public mutating func beginGateHold() {
        isHoldingGate = true
    }

    public mutating func endGateHold(currentFilename: String?) -> [Action] {
        isHoldingGate = false
        return advanceAfterGateOpens(
            finishedFilename: nil,
            outcome: nil,
            currentFilename: currentFilename
        )
    }

    // MARK: - Deleting

    /// Begins deleting `filename`, flushing any unsaved, in-flight, queued, or retained-failed
    /// bytes first so Recently Deleted always receives the latest version (56, 222).
    public mutating func requestDelete(
        filename: String,
        isCurrent: Bool,
        bufferText: String,
        baselineHash: String?
    ) -> Action? {
        guard !deletingFilenames.contains(filename) else { return nil }
        if pendingManualRename?.filename == filename { pendingManualRename = nil }
        deletingFilenames.insert(filename)

        if isCurrent {
            queuedWrites.removeAll { $0.filename == filename }
            retainedFailedDeletes.removeAll { $0.filename == filename }
            retainedFailures.removeAll { $0.sourceFilename == filename }
            let pending = PendingDelete(filename: filename, text: bufferText, diskHash: baselineHash)
            if isWriting {
                pendingDeletes.append(pending)
                return nil
            }
            if pending.hash != baselineHash {
                pendingDeletes.append(pending)
                return startPendingDeleteWrite(pending)
            }
            return .delete(filename: filename)
        }

        // Non-current note (e.g. deleted from ⌘P after departing via ⌘N).
        let snapshot: PendingDelete? = {
            if let idx = queuedWrites.firstIndex(where: { $0.filename == filename }) {
                let q = queuedWrites.remove(at: idx)
                return PendingDelete(filename: filename, text: q.text, diskHash: q.diskHash)
            }
            if let active = inFlightWrite, active.filename == filename {
                return PendingDelete(filename: filename, text: active.text, diskHash: active.diskHash)
            }
            if let idx = retainedFailedDeletes.firstIndex(where: { $0.filename == filename }) {
                return retainedFailedDeletes.remove(at: idx)
            }
            if let idx = retainedFailures.firstIndex(where: { $0.sourceFilename == filename }) {
                let r = retainedFailures.remove(at: idx)
                return PendingDelete(filename: filename, text: r.text, diskHash: r.expectedHash)
            }
            return nil
        }()
        retainedFailedDeletes.removeAll { $0.filename == filename }
        retainedFailures.removeAll { $0.sourceFilename == filename }

        if let pending = snapshot {
            pendingDeletes.append(pending)
            if !isWriting {
                return startPendingDeleteWrite(pending)
            }
            return nil
        }
        return .delete(filename: filename)
    }

    public mutating func finishDelete(filename: String) {
        deletingFilenames.remove(filename)
    }

    // MARK: - Renaming

    /// Requests a manual rename (⌘K → Rename File…). Deferred behind `isWriting` so a queued
    /// write never lands against the old filename after the rename (103, 222).
    public mutating func requestManualRename(
        filename: String,
        to newName: String,
        text: String
    ) -> Action? {
        if isWriting {
            pendingManualRename = ManualRename(filename: filename, newName: newName, text: text)
            return nil
        }
        return .rename(filename: filename, to: newName, text: text)
    }

    /// Updates all queued/pending/retained entries after an automatic, manual, or external rename.
    public mutating func repoint(from old: String, to new: String) {
        var movedDelete = false
        for i in pendingDeletes.indices where pendingDeletes[i].filename == old {
            pendingDeletes[i].filename = new
            movedDelete = true
        }
        for i in queuedWrites.indices where queuedWrites[i].filename == old {
            queuedWrites[i].filename = new
        }
        if pendingManualRename?.filename == old {
            pendingManualRename?.filename = new
        }
        for i in retainedFailedDeletes.indices where retainedFailedDeletes[i].filename == old {
            retainedFailedDeletes[i].filename = new
        }
        for i in retainedFailures.indices where retainedFailures[i].sourceFilename == old {
            let item = retainedFailures[i]
            retainedFailures[i] = RecoverySnapshot(
                sourceFilename: new,
                expectedHash: item.expectedHash,
                text: item.text,
                caret: item.caret
            )
        }
        if movedDelete {
            deletingFilenames.remove(old)
            deletingFilenames.insert(new)
        }
    }

    public mutating func forgetExternallyDeleted(_ filename: String) {
        queuedWrites.removeAll { $0.filename == filename }
        if pendingManualRename?.filename == filename { pendingManualRename = nil }
        retainedFailedDeletes.removeAll { $0.filename == filename }
        retainedFailures.removeAll { $0.sourceFilename == filename }
    }

    // MARK: - Draft creation

    @discardableResult
    public mutating func advanceDraftGeneration() -> Int {
        draftGeneration &+= 1
        return draftGeneration
    }

    /// Starts or updates the current draft's creation. Updates an in-flight generation even when
    /// cleared so departing via `⌘N` does not leave erased bytes behind (222).
    public mutating func requestDraftCreation(text: String) -> DraftCreationAction {
        let generation = draftGeneration
        if materialisingDrafts[generation] != nil {
            materialisingDrafts[generation] = text
            return .none
        }
        guard Self.hasNonWhitespace(text) else { return .none }
        materialisingDrafts[generation] = text
        return .create(generation: generation, text: text)
    }

    /// Completes a draft creation (`createdFilename == nil` indicates failure).
    public mutating func finishDraftCreation(
        generation: Int,
        createdFilename: String?,
        createdHash: String?,
        isStillDraft: Bool
    ) -> DraftCompletionAction {
        let latestText = materialisingDrafts.removeValue(forKey: generation) ?? ""
        if let createdFilename, let createdHash {
            if isStillDraft, draftGeneration == generation {
                return .adoptInPlace
            }
            if Self.normalizedHash(of: latestText) != createdHash {
                let id = UUID()
                detachedWrites[id] = DetachedWrite(
                    filename: createdFilename, text: latestText, expectedHash: createdHash
                )
                return .writeTail(
                    id: id, filename: createdFilename, text: latestText, expectedHash: createdHash
                )
            }
            return .none
        }

        // Creation failed: retain only if the user already departed this draft and text is non-empty.
        if draftGeneration != generation {
            retainFailure(filename: nil, expectedHash: nil, text: latestText)
        }
        return .none
    }

    public mutating func finishDetachedWrite(id: UUID, succeeded: Bool) {
        guard let entry = detachedWrites.removeValue(forKey: id) else { return }
        if !succeeded {
            retainFailure(
                filename: entry.filename, expectedHash: entry.expectedHash, text: entry.text
            )
        }
    }

    public mutating func recordDetachedCreate(text: String) -> UUID {
        let id = UUID()
        detachedCreates[id] = text
        return id
    }

    public mutating func finishDetachedCreate(id: UUID, succeeded: Bool) {
        guard let text = detachedCreates.removeValue(forKey: id) else { return }
        if !succeeded {
            retainFailure(filename: nil, expectedHash: nil, text: text)
        }
    }

    // MARK: - Reopen reconciliation, drain retries, recovery, reset

    /// Reconciles disk bytes against any in-flight/queued write or retained failure when the user
    /// reopens `filename` (8, 222).
    public mutating func reconcileReopened(
        filename: String,
        diskText: String,
        diskHash: String
    ) -> (text: String, baselineHash: String, needsFlush: Bool) {
        let failedDelete = retainedFailedDeletes.first { $0.filename == filename }
        retainedFailedDeletes.removeAll { $0.filename == filename }
        let failedWrite = retainedFailures.first { $0.sourceFilename == filename }
        retainedFailures.removeAll { $0.sourceFilename == filename }

        if let pending = queuedWrites.first(where: { $0.filename == filename })
            ?? (inFlightWrite?.filename == filename ? inFlightWrite : nil),
           pending.hash != diskHash {
            return (text: pending.text, baselineHash: pending.diskHash ?? diskHash, needsFlush: false)
        }

        let retained: (text: String, hash: String, expectedHash: String?)? = {
            if let failedDelete {
                return (failedDelete.text, failedDelete.hash, failedDelete.diskHash)
            }
            if let failedWrite {
                return (failedWrite.text, Self.normalizedHash(of: failedWrite.text), failedWrite.expectedHash)
            }
            return nil
        }()

        // Keep pre-failure `expectedHash` as `baselineHash` when local edits differ from both disk
        // and the pre-failure baseline, so a remote edit made since failure produces a conflict
        // sibling rather than being clobbered (8, 222).
        if let retained, retained.hash != diskHash, retained.hash != retained.expectedHash {
            return (
                text: retained.text,
                baselineHash: retained.expectedHash ?? diskHash,
                needsFlush: true
            )
        }
        return (text: diskText, baselineHash: diskHash, needsFlush: false)
    }

    /// Moves any retained failures back into the active gate (for existing files) or detached
    /// creates (for uncreated drafts) once at the start of `flushAndDrain` (222).
    public mutating func takeDrainRetries(
        currentFilename: String?
    ) -> (gateActions: [Action], draftCreates: [(id: UUID, text: String)]) {
        if let currentFilename {
            retainedFailedDeletes.removeAll { $0.filename == currentFilename }
            retainedFailures.removeAll { $0.sourceFilename == currentFilename }
        }

        if !retainedFailedDeletes.isEmpty {
            let retries = retainedFailedDeletes
            retainedFailedDeletes.removeAll()
            for item in retries {
                deletingFilenames.insert(item.filename)
                pendingDeletes.append(item)
            }
        }

        var draftCreates: [(id: UUID, text: String)] = []
        if !retainedFailures.isEmpty {
            let retries = retainedFailures
            retainedFailures.removeAll()
            for item in retries {
                if let source = item.sourceFilename {
                    let queued = Snapshot(
                        filename: source, text: item.text, diskHash: item.expectedHash
                    )
                    if let idx = queuedWrites.firstIndex(where: { $0.filename == source }) {
                        queuedWrites[idx] = queued
                    } else {
                        queuedWrites.append(queued)
                    }
                } else {
                    let id = recordDetachedCreate(text: item.text)
                    draftCreates.append((id: id, text: item.text))
                }
            }
        }

        let gateActions = isWriting
            ? []
            : advanceAfterGateOpens(finishedFilename: nil, outcome: nil, currentFilename: currentFilename)
        return (gateActions: gateActions, draftCreates: draftCreates)
    }

    /// Collects all non-empty unsaved snapshots for cross-vault missing-folder recovery, stripped
    /// of old-vault filenames/hashes so every restored note uses exclusive creation (222).
    public func recoverySnapshots(
        currentFilename: String?,
        isDraft: Bool,
        bufferText: String,
        baselineHash: String?,
        caret: Int
    ) -> [RecoverySnapshot] {
        var snapshots: [RecoverySnapshot] = []
        func appendIfNonEmpty(_ text: String, caret: Int = 0) {
            guard Self.hasNonWhitespace(text) else { return }
            snapshots.append(RecoverySnapshot(text: text, caret: caret))
        }

        for item in retainedFailures { appendIfNonEmpty(item.text, caret: item.caret) }
        for text in detachedCreates.values { appendIfNonEmpty(text) }
        for item in retainedFailedDeletes { appendIfNonEmpty(item.text) }
        for item in pendingDeletes where item.filename != currentFilename {
            appendIfNonEmpty(item.text)
        }
        for (generation, text) in materialisingDrafts where generation != draftGeneration {
            appendIfNonEmpty(text)
        }
        for entry in detachedWrites.values { appendIfNonEmpty(entry.text) }
        if let active = inFlightWrite,
           active.filename != currentFilename,
           !queuedWrites.contains(where: { $0.filename == active.filename }),
           !pendingDeletes.contains(where: { $0.filename == active.filename }) {
            appendIfNonEmpty(active.text)
        }
        for item in queuedWrites where item.filename != currentFilename {
            appendIfNonEmpty(item.text)
        }

        let currentUnsaved: Bool = {
            if isDraft { return true }
            guard let filename = currentFilename else { return false }
            if pendingDeletes.contains(where: { $0.filename == filename }) { return true }
            return !deletingFilenames.contains(filename)
                && Self.normalizedHash(of: bufferText) != baselineHash
        }()
        if currentUnsaved {
            appendIfNonEmpty(bufferText, caret: caret)
        }
        return snapshots
    }

    public mutating func reset() {
        draftGeneration &+= 1
        inFlightWrite = nil
        isHoldingGate = false
        queuedWrites.removeAll()
        deletingFilenames.removeAll()
        pendingDeletes.removeAll()
        pendingManualRename = nil
        materialisingDrafts.removeAll()
        detachedWrites.removeAll()
        detachedCreates.removeAll()
        retainedFailures.removeAll()
        retainedFailedDeletes.removeAll()
    }

    // MARK: - Private transition engine

    private mutating func startPendingDeleteWrite(_ pending: PendingDelete) -> Action {
        inFlightWrite = Snapshot(
            filename: pending.filename, text: pending.text, diskHash: pending.diskHash
        )
        return .writeForDelete(
            filename: pending.filename, text: pending.text, expectedHash: pending.diskHash
        )
    }

    private mutating func retainFailure(filename: String?, expectedHash: String?, text: String) {
        if let filename {
            retainedFailures.removeAll { $0.sourceFilename == filename }
            // Keep empty/whitespace writes for existing files so clearing a note and departing
            // still retries on drain instead of leaving stale text on disk (222).
            retainedFailures.append(
                RecoverySnapshot(sourceFilename: filename, expectedHash: expectedHash, text: text)
            )
            return
        }
        guard Self.hasNonWhitespace(text) else { return }
        retainedFailures.append(RecoverySnapshot(text: text))
    }

    private mutating func retainFailedDeleteIfDetached(
        _ failed: PendingDelete, currentFilename: String?
    ) {
        guard failed.filename != currentFilename else { return }
        retainedFailedDeletes.removeAll { $0.filename == failed.filename }
        retainedFailedDeletes.append(failed)
    }

    private mutating func advanceAfterGateOpens(
        finishedFilename: String?,
        outcome: WriteOutcome?,
        currentFilename: String?
    ) -> [Action] {
        var actions: [Action] = []

        if let finishedFilename,
           let qIndex = queuedWrites.firstIndex(where: { $0.filename == finishedFilename }) {
            switch outcome {
            case .written(let hash):
                queuedWrites[qIndex].diskHash = hash
                if queuedWrites[qIndex].hash == hash { queuedWrites.remove(at: qIndex) }
            case .conflicted(let sibling, let hash):
                queuedWrites[qIndex].filename = sibling
                queuedWrites[qIndex].diskHash = hash
                if queuedWrites[qIndex].hash == hash { queuedWrites.remove(at: qIndex) }
            case .failed:
                let dropped = queuedWrites.remove(at: qIndex)
                if dropped.filename != currentFilename {
                    retainFailure(
                        filename: dropped.filename,
                        expectedHash: dropped.diskHash,
                        text: dropped.text
                    )
                }
            case nil:
                break
            }
        }

        if let finishedFilename,
           let index = pendingDeletes.firstIndex(where: { $0.filename == finishedFilename }) {
            if let started = resolvePendingDelete(
                at: index, outcome: outcome, currentFilename: currentFilename, actions: &actions
            ) {
                actions.append(started)
                return actions
            }
        }

        while !isWriting, !pendingDeletes.isEmpty {
            if let started = resolvePendingDelete(
                at: 0, outcome: nil, currentFilename: currentFilename, actions: &actions
            ) {
                actions.append(started)
                return actions
            }
        }

        while !isWriting, !queuedWrites.isEmpty {
            let next = queuedWrites.removeFirst()
            guard !deletingFilenames.contains(next.filename) else { continue }
            guard next.hash != next.diskHash else { continue }
            inFlightWrite = next
            actions.append(
                .write(filename: next.filename, text: next.text, expectedHash: next.diskHash)
            )
            return actions
        }

        if !isWriting, let manual = pendingManualRename {
            pendingManualRename = nil
            actions.append(.rename(filename: manual.filename, to: manual.newName, text: manual.text))
        }

        return actions
    }

    /// Evaluates `pendingDeletes[index]` and either appends `.delete`, aborts it, or starts a
    /// pre-delete write (returned directly so the caller stops advancing behind `inFlightWrite`).
    private mutating func resolvePendingDelete(
        at index: Int,
        outcome: WriteOutcome?,
        currentFilename: String?,
        actions: inout [Action]
    ) -> Action? {
        switch outcome {
        case .written(let hash):
            pendingDeletes[index].diskHash = hash
        case .conflicted(let sibling, let hash):
            pendingDeletes[index].filename = sibling
            pendingDeletes[index].diskHash = hash
        case .failed:
            let failed = pendingDeletes.remove(at: index)
            deletingFilenames.remove(failed.filename)
            retainFailedDeleteIfDetached(failed, currentFilename: currentFilename)
            return nil
        case nil:
            break
        }

        let item = pendingDeletes[index]
        if item.diskHash == item.hash {
            pendingDeletes.remove(at: index)
            actions.append(.delete(filename: item.filename))
            return nil
        }
        return startPendingDeleteWrite(item)
    }
}
