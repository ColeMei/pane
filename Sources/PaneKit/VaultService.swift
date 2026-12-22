import Foundation
import os

/// Immutable identity of one vault binding (decision 222).
///
/// Every write, download, scan and reply captures the session that was current when the request
/// began. Switching the vault mints a new session, so work already in flight against the old folder
/// never touches the new one and its reply is dropped on arrival.
public struct VaultSession: Equatable, Hashable, Sendable {
    public let id: UUID
    public let url: URL

    public init(id: UUID = UUID(), url: URL) {
        self.id = id
        self.url = url
    }
}

/// All vault I/O, split into separate write and search/index lanes, with every result handed back
/// on the main actor (decisions 13, 86, 222).
///
/// - `writeQueue` serialises mutations and single-note interactive file I/O (writes, creates,
///   renames, deletes, single-note loads and disk-state probes) so write-then-delete (56),
///   write-then-rename (103), and write-then-load ordering hold without ever queueing a pending
///   save behind a multi-second search or index scan (222).
/// - `indexQueue` exclusively owns `NoteIndex` and runs full-vault refreshes, ⌘P queries, menu
///   titles, and Recently Deleted listings/purges.
/// - `downloads` runs blocking iCloud `materialize` polls (86).
///
/// Lives in `PaneKit` (pure Foundation) so queue priority, drain timeouts, and vault-session
/// fencing are unit-tested without a window server.
public final class VaultService: @unchecked Sendable {

    private let writeQueue = DispatchQueue(label: "dev.colemei.pane.vault.write", qos: .userInitiated)
    private let indexQueue = DispatchQueue(label: "dev.colemei.pane.vault.index", qos: .userInitiated)
    private let downloads = DispatchQueue(label: "dev.colemei.pane.vault.download", qos: .utility)
    /// Multi-file FSEvents rename candidate hashing runs here so a bulk external burst never
    /// queues pending saves or quit drain behind thousands of file reads (222).
    private let scanQueue = DispatchQueue(label: "dev.colemei.pane.vault.scan", qos: .utility)
    /// Listings and retention purges for Recently Deleted run here so they neither stall behind a
    /// vault search on `indexQueue` nor block saves on `writeQueue` (222).
    private let deletedQueue = DispatchQueue(label: "dev.colemei.pane.vault.deleted", qos: .utility)
    /// Serialises mutations and directory listings on `deletedStore` across `writeQueue` and
    /// `deletedQueue` so `purgeDeleted` can never race `delete`, `restoreDeleted`, or `forgetDeleted`.
    private let deletedStoreLock = NSLock()

    /// Owned exclusively by `indexQueue`.
    private let index = NoteIndex()
    /// Disposable SQLite cache (PLAN-0.8.0 D1–D3); nil when disabled, unconfigured, or fell back.
    private var diskIndex: SQLiteNoteIndex?
    private var diskIndexOpened = false
    private var useDiskIndexFlag: Bool
    /// Session whose entries `index`/`diskIndex` currently hold; touched only on `indexQueue`.
    private var indexSessionID: UUID
    /// Whether `index.refresh` has completed at least once for `indexSessionID`; touched only on `indexQueue`.
    private var indexHasRefreshed = false
    /// Monotonic token fencing cooperative background reconcile batches on `indexQueue`.
    private var activeReconcileToken: UInt64 = 0
    private var activeReconcilePlan: SQLiteNoteIndex.ReconcilePlan?
    private var isReconcileInFlight = false
    private var lastReconcileCompletedAt: Date?

    private struct DiskIndexStatus: Sendable {
        var active: Bool = false
        var url: URL? = nil
    }
    private let diskIndexStatus = OSAllocatedUnfairLock(initialState: DiskIndexStatus())
    /// Bumped immediately from `shutdown()` / `setVault()` so queued reconcile batches stop early.
    private let reconcileCancelEpoch = OSAllocatedUnfairLock(initialState: UInt64(0))

    /// Resolved once at init so both `writeQueue` and `indexQueue` read an immutable value.
    private let deletedStore: URL?
    private let cacheDirectory: URL?
    private let reconcileBatchSize: Int
    private let availabilityOf: @Sendable (URL) -> NoteAvailability
    private let materialize: @Sendable (URL) throws -> Void

    private let sessionLock: OSAllocatedUnfairLock<VaultSession>

    private struct QueryFence: Sendable {
        var sessionID: UUID
        var generation: Int = 0
        var epoch: UInt64 = 0
    }

    /// Tracks the latest active ⌘P query generation/epoch so `indexQueue` drops superseded searches
    /// before starting or mid-scan (225, PLAN-0.8.0 D6).
    private let queryFence: OSAllocatedUnfairLock<QueryFence>

    private struct PendingWriteReply {
        let id: UInt64
        let session: VaultSession
        let body: @MainActor () -> Void
    }

    private struct PendingReplyState {
        var nextID: UInt64 = 0
        var entries: [PendingWriteReply] = []
    }

    /// Completed write-gate replies (`write`, `create`, `rename`, `renameFollowingTitle`) waiting
    /// to run on `@MainActor`. Normal delivery pops by `id` in `DispatchQueue.main.async` so order
    /// against `load`/`delete` is preserved; `drain(timeout:)` also flushes them synchronously on
    /// `@MainActor` without pumping the run loop, so a follow-up edit queued while a write or draft
    /// creation was already in flight lands before quit or Move Notes returns (222).
    private let pendingWriteReplies = OSAllocatedUnfairLock(initialState: PendingReplyState())

    public init(
        vault: URL,
        deletedStore: URL? = try? RecentlyDeleted.standardStore(),
        cacheDirectory: URL? = nil,
        useDiskIndex: Bool = true,
        reconcileBatchSize: Int = 50,
        availabilityOf: @escaping @Sendable (URL) -> NoteAvailability = VaultIO.availability(of:),
        materialize: @escaping @Sendable (URL) throws -> Void = { try VaultIO.materialize($0) }
    ) {
        let initial = VaultSession(url: vault)
        self.sessionLock = OSAllocatedUnfairLock(initialState: initial)
        self.queryFence = OSAllocatedUnfairLock(initialState: QueryFence(sessionID: initial.id))
        self.indexSessionID = initial.id
        self.deletedStore = deletedStore
        self.cacheDirectory = cacheDirectory
        self.useDiskIndexFlag = useDiskIndex
        self.reconcileBatchSize = max(1, reconcileBatchSize)
        self.availabilityOf = availabilityOf
        self.materialize = materialize
    }

    public var isUsingDiskIndex: Bool {
        diskIndexStatus.withLock { $0.active }
    }

    public var indexCacheURL: URL? {
        diskIndexStatus.withLock { $0.url }
    }

    /// Switches between SQLite cache and in-memory fallback at runtime when `"useDiskIndex"` is
    /// edited in `settings.json` (PLAN-0.8.0 D1).
    public func setUseDiskIndex(_ enabled: Bool) {
        let session = currentSession
        reconcileCancelEpoch.withLock { $0 &+= 1 }
        indexQueue.async {
            guard self.isCurrent(session) else { return }
            guard self.useDiskIndexFlag != enabled else { return }
            self.useDiskIndexFlag = enabled
            self.diskIndex?.close()
            self.diskIndex = nil
            self.diskIndexOpened = false
            self.index.reset()
            self.indexHasRefreshed = false
            self.activeReconcilePlan = nil
            self.isReconcileInFlight = false
            self.lastReconcileCompletedAt = nil
            self.diskIndexStatus.withLock {
                $0.active = false
                $0.url = nil
            }
            self.syncIndexSession(session)
        }
    }

    /// Runs a cooperative background reconcile off the main thread (PLAN-0.8.0 D3 layer 3, D5).
    ///
    /// Lists the vault directory immediately so ⌘P can open and browse right away, then indexes
    /// changed/new bodies in small batches that yield between turns so interactive ⌘P queries and
    /// Layer 1 writes never stall behind a large build.
    public func startBackgroundReconcile(
        onProgress: (@MainActor (Int, Int) -> Void)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        let session = currentSession
        let cancelEpoch = reconcileCancelEpoch.withLock { $0 }
        indexQueue.async {
            self.beginReconcileOnIndexQueue(
                session: session,
                cancelEpoch: cancelEpoch,
                onProgress: onProgress,
                completion: completion
            )
        }
    }

    /// Runs a background reconcile on summon only if the last completed reconcile is older than
    /// `maxAge` (default ~10 minutes — PLAN-0.8.0 D3 layer 3).
    public func reconcileIfStale(
        maxAge: TimeInterval = 600,
        onProgress: (@MainActor (Int, Int) -> Void)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        let session = currentSession
        let cancelEpoch = reconcileCancelEpoch.withLock { $0 }
        indexQueue.async {
            guard self.isCurrent(session) else { return }
            self.syncIndexSession(session)
            if self.isReconcileInFlight {
                self.deliverOnMain(session: session) { completion?(true) }
                return
            }
            if let last = self.lastReconcileCompletedAt, Date().timeIntervalSince(last) < maxAge {
                self.deliverOnMain(session: session) { completion?(true) }
                return
            }
            self.beginReconcileOnIndexQueue(
                session: session,
                cancelEpoch: cancelEpoch,
                onProgress: onProgress,
                completion: completion
            )
        }
    }

    /// Re-checks specific paths on disk after an FSEvents callback, never reading meaning into
    /// event flags and never materialising evicted notes (PLAN-0.8.0 D3 layer 2).
    public func reconcilePaths(
        _ filenames: [String],
        completion: (@MainActor () -> Void)? = nil
    ) {
        let session = currentSession
        indexQueue.async {
            guard self.isCurrent(session) else { return }
            self.syncIndexSession(session)
            if self.diskIndex != nil {
                for name in filenames {
                    guard self.isCurrent(session) else { return }
                    if let activeDisk = self.diskIndex {
                        self.performDiskWrite(session: session, disk: activeDisk) { d in
                            try d.reconcilePath(name, in: session.url, availabilityOf: self.availabilityOf)
                        }
                    }
                }
            } else {
                if (try? self.index.refresh(vault: session.url, availabilityOf: self.availabilityOf)) != nil {
                    self.indexHasRefreshed = true
                }
            }
            self.deliverOnMain(session: session) { completion?() }
        }
    }

    /// Drains pending saves, cancels background indexing, and closes the SQLite cache cleanly
    /// (purging deleted text and checkpointing WAL — PLAN-0.8.0 §7 item 6c).
    public func shutdown(timeout: TimeInterval = 2.0) {
        let deadline = Date().addingTimeInterval(max(0, timeout))
        _ = drain(timeout: timeout)
        reconcileCancelEpoch.withLock { $0 &+= 1 }
        let remaining = max(0.05, deadline.timeIntervalSinceNow)
        let closed = DispatchSemaphore(value: 0)
        indexQueue.async {
            self.activeReconcileToken &+= 1
            self.activeReconcilePlan = nil
            self.isReconcileInFlight = false
            self.diskIndex?.close()
            self.diskIndex = nil
            self.diskIndexOpened = false
            self.diskIndexStatus.withLock {
                $0.active = false
                $0.url = nil
            }
            closed.signal()
        }
        _ = closed.wait(timeout: .now() + remaining)
    }

    public var currentSession: VaultSession {
        sessionLock.withLock { $0 }
    }

    public func isCurrent(_ session: VaultSession) -> Bool {
        sessionLock.withLock { $0.id == session.id }
    }

    /// Binds the service to a new vault folder by minting a fresh immutable `VaultSession` (222).
    ///
    /// Callers switching or moving the vault must flush and drain pending writes first (56, 140,
    /// 222). Any stale replies from the previous session are dropped, and `NoteIndex` resets on
    /// `indexQueue` before serving the new session.
    @discardableResult
    public func setVault(_ url: URL) -> VaultSession {
        let next = VaultSession(url: url)
        sessionLock.withLock { $0 = next }
        queryFence.withLock { fence in
            fence.sessionID = next.id
            fence.generation = 0
            fence.epoch &+= 1
        }
        pendingWriteReplies.withLock { state in
            state.entries.removeAll { $0.session.id != next.id }
        }
        reconcileCancelEpoch.withLock { $0 &+= 1 }
        indexQueue.async {
            guard self.isCurrent(next) else { return }
            self.syncIndexSession(next)
        }
        return next
    }

    // MARK: - Delivery and index helpers

    /// Must be called on `indexQueue`. Resets/reopens the index the first time `indexQueue` serves
    /// a session so entries from a previous vault can never leak into `titles()` or `queryNotes()`.
    private func syncIndexSession(_ session: VaultSession) {
        if indexSessionID != session.id {
            diskIndex?.close()
            diskIndex = nil
            diskIndexOpened = false
            index.reset()
            indexSessionID = session.id
            indexHasRefreshed = false
            activeReconcileToken &+= 1
            activeReconcilePlan = nil
            isReconcileInFlight = false
            lastReconcileCompletedAt = nil
            diskIndexStatus.withLock {
                $0.active = false
                $0.url = nil
            }
        }
        if !diskIndexOpened {
            diskIndexOpened = true
            if useDiskIndexFlag, let dir = cacheDirectory {
                do {
                    let opened = try SQLiteNoteIndex(vault: session.url, cacheDirectory: dir)
                    let dbURL = opened.dbURL
                    diskIndex = opened
                    diskIndexStatus.withLock {
                        $0.active = true
                        $0.url = dbURL
                    }
                } catch {
                    // D1 / §7 item 5: if SQLite cache cannot be created, fall back to in-memory.
                    diskIndex = nil
                    diskIndexStatus.withLock {
                        $0.active = false
                        $0.url = nil
                    }
                }
            }
        }
    }

    /// Silently drops and rebuilds a corrupt SQLite index (227), then kicks off a background
    /// reconcile to repopulate it from disk. Falls back to in-memory `NoteIndex` if recreating
    /// the cache fails. Must run on `indexQueue`.
    @discardableResult
    private func recoverCorruptDiskIndex(
        session: VaultSession,
        disk: SQLiteNoteIndex,
        startReconcile: Bool = true
    ) -> Bool {
        activeReconcileToken &+= 1
        activeReconcilePlan = nil
        isReconcileInFlight = false
        lastReconcileCompletedAt = nil
        do {
            try disk.rebuildEmpty()
            let dbURL = disk.dbURL
            diskIndexStatus.withLock {
                $0.active = true
                $0.url = dbURL
            }
            if startReconcile {
                let cancelEpoch = reconcileCancelEpoch.withLock { $0 }
                beginReconcileOnIndexQueue(
                    session: session,
                    cancelEpoch: cancelEpoch,
                    onProgress: nil,
                    completion: nil,
                    allowCorruptionRecovery: false
                )
            }
            return true
        } catch {
            disk.close()
            diskIndex = nil
            diskIndexStatus.withLock {
                $0.active = false
                $0.url = nil
            }
            return false
        }
    }

    /// Executes a SQLite index write on `indexQueue`; if SQLite reports corruption, rebuilds the
    /// cache cleanly, retries the write once, and triggers a background reconcile for the vault (227).
    private func performDiskWrite(
        session: VaultSession,
        disk: SQLiteNoteIndex,
        _ op: (SQLiteNoteIndex) throws -> Void
    ) {
        do {
            try op(disk)
            if disk.corrupted {
                if recoverCorruptDiskIndex(session: session, disk: disk, startReconcile: true) {
                    _ = try? op(disk)
                }
            }
        } catch let error as SQLiteNoteIndex.IndexError where error.isCorruption {
            if recoverCorruptDiskIndex(session: session, disk: disk, startReconcile: true) {
                _ = try? op(disk)
            }
        } catch {
            // Non-corruption error (e.g. closed) — ignore.
        }
    }

    /// Must be called on `indexQueue`.
    private func beginReconcileOnIndexQueue(
        session: VaultSession,
        cancelEpoch: UInt64,
        onProgress: (@MainActor (Int, Int) -> Void)?,
        completion: (@MainActor (Bool) -> Void)?,
        allowCorruptionRecovery: Bool = true
    ) {
        guard isCurrent(session), reconcileCancelEpoch.withLock({ $0 }) == cancelEpoch else {
            deliverOnMain(session: session) { completion?(false) }
            return
        }
        syncIndexSession(session)
        activeReconcileToken &+= 1
        activeReconcilePlan = nil
        let token = activeReconcileToken

        guard let disk = diskIndex else {
            let ok = (try? index.refresh(vault: session.url, availabilityOf: availabilityOf)) != nil
            if ok {
                indexHasRefreshed = true
                lastReconcileCompletedAt = Date()
            }
            deliverOnMain(session: session) { completion?(ok) }
            return
        }

        let initialPlan: SQLiteNoteIndex.ReconcilePlan
        do {
            initialPlan = try disk.beginReconcile(vault: session.url)
        } catch let error as SQLiteNoteIndex.IndexError where allowCorruptionRecovery && error.isCorruption {
            if recoverCorruptDiskIndex(session: session, disk: disk, startReconcile: false) {
                beginReconcileOnIndexQueue(
                    session: session,
                    cancelEpoch: cancelEpoch,
                    onProgress: onProgress,
                    completion: completion,
                    allowCorruptionRecovery: false
                )
            } else {
                deliverOnMain(session: session) { completion?(false) }
            }
            return
        } catch {
            deliverOnMain(session: session) { completion?(false) }
            return
        }

        if initialPlan.isComplete {
            isReconcileInFlight = false
            lastReconcileCompletedAt = Date()
            let indexed = disk.indexedNotes
            let total = disk.totalNotes
            deliverOnMain(session: session) {
                onProgress?(indexed, total)
                completion?(true)
            }
            return
        }

        activeReconcilePlan = initialPlan
        isReconcileInFlight = true
        if disk.indexedNotes < disk.totalNotes {
            let indexed = disk.indexedNotes
            let total = disk.totalNotes
            deliverOnMain(session: session) { onProgress?(indexed, total) }
        }

        scheduleReconcileStep(
            session: session,
            token: token,
            cancelEpoch: cancelEpoch,
            onProgress: onProgress,
            completion: completion,
            allowCorruptionRecovery: allowCorruptionRecovery
        )
    }

    private func scheduleReconcileStep(
        session: VaultSession,
        token: UInt64,
        cancelEpoch: UInt64,
        onProgress: (@MainActor (Int, Int) -> Void)?,
        completion: (@MainActor (Bool) -> Void)?,
        allowCorruptionRecovery: Bool = true
    ) {
        indexQueue.async {
            guard self.isCurrent(session),
                  self.activeReconcileToken == token,
                  self.reconcileCancelEpoch.withLock({ $0 }) == cancelEpoch,
                  let disk = self.diskIndex,
                  var plan = self.activeReconcilePlan else {
                if self.activeReconcileToken == token {
                    self.activeReconcilePlan = nil
                    self.isReconcileInFlight = false
                }
                self.deliverOnMain(session: session) { completion?(false) }
                return
            }
            do {
                let prevIndexed = disk.indexedNotes
                let prevTotal = disk.totalNotes
                let prevWrites = plan.writesInPass
                let status = try disk.stepReconcile(
                    &plan,
                    vault: session.url,
                    batchSize: self.reconcileBatchSize,
                    availabilityOf: self.availabilityOf
                )
                let batchChanged = status.indexed != prevIndexed
                    || status.total != prevTotal
                    || plan.writesInPass != prevWrites
                if status.done {
                    self.activeReconcilePlan = nil
                    self.isReconcileInFlight = false
                    self.lastReconcileCompletedAt = Date()
                    let passChanged = batchChanged || plan.writesInPass > 0
                    self.deliverOnMain(session: session) {
                        if passChanged {
                            onProgress?(status.indexed, status.total)
                        }
                        completion?(true)
                    }
                } else {
                    self.activeReconcilePlan = plan
                    if batchChanged {
                        self.deliverOnMain(session: session) {
                            onProgress?(status.indexed, status.total)
                        }
                    }
                    self.scheduleReconcileStep(
                        session: session,
                        token: token,
                        cancelEpoch: cancelEpoch,
                        onProgress: onProgress,
                        completion: completion,
                        allowCorruptionRecovery: allowCorruptionRecovery
                    )
                }
            } catch let error as SQLiteNoteIndex.IndexError where allowCorruptionRecovery && error.isCorruption {
                if self.recoverCorruptDiskIndex(session: session, disk: disk, startReconcile: false) {
                    self.beginReconcileOnIndexQueue(
                        session: session,
                        cancelEpoch: cancelEpoch,
                        onProgress: onProgress,
                        completion: completion,
                        allowCorruptionRecovery: false
                    )
                } else {
                    self.deliverOnMain(session: session) { completion?(false) }
                }
            } catch {
                self.activeReconcilePlan = nil
                self.isReconcileInFlight = false
                self.deliverOnMain(session: session) { completion?(false) }
            }
        }
    }

    private func isQueryActive(session: VaultSession, generation: Int, epoch: UInt64) -> Bool {
        guard isCurrent(session) else { return false }
        return queryFence.withLock {
            $0.sessionID == session.id && $0.generation == generation && $0.epoch == epoch
        }
    }

    /// Cancels any in-flight ⌘P search on `indexQueue` (e.g., when the switcher closes) (225).
    public func invalidateQueries() {
        queryFence.withLock { $0.epoch &+= 1 }
    }

    /// A replacement editor restarts its query numbers. Fence out the retired page first (233).
    public func resetEditorQueries() {
        queryFence.withLock { fence in
            fence.epoch &+= 1
            fence.generation = 0
        }
    }

    private func enqueueIndexUpdate(
        session: VaultSession,
        filename: String,
        text: String,
        modified: Date,
        fileMeta: VaultIO.FileMetadata? = nil
    ) {
        let size = fileMeta?.size ?? Int64(text.utf8.count)
        let mtimeNs = fileMeta?.mtimeNs ?? Int64(modified.timeIntervalSince1970 * 1_000_000_000.0)
        indexQueue.async {
            guard self.isCurrent(session) else { return }
            self.syncIndexSession(session)
            if let disk = self.diskIndex {
                self.performDiskWrite(session: session, disk: disk) { d in
                    try d.upsertFromWrite(filename: filename, text: text, size: size, mtimeNs: mtimeNs)
                }
            } else {
                self.index.update(filename: filename, text: text, modified: fileMeta?.modified ?? modified)
            }
        }
    }

    private func enqueueIndexForget(session: VaultSession, filename: String) {
        indexQueue.async {
            guard self.isCurrent(session) else { return }
            self.syncIndexSession(session)
            if let disk = self.diskIndex {
                self.performDiskWrite(session: session, disk: disk) { d in
                    try d.forget(filename)
                }
            } else {
                self.index.forget(filename)
            }
        }
    }

    private func enqueueIndexRename(
        session: VaultSession,
        from oldName: String,
        to newName: String,
        text: String,
        modified: Date,
        fileMeta: VaultIO.FileMetadata? = nil
    ) {
        let size = fileMeta?.size ?? Int64(text.utf8.count)
        let mtimeNs = fileMeta?.mtimeNs ?? Int64(modified.timeIntervalSince1970 * 1_000_000_000.0)
        indexQueue.async {
            guard self.isCurrent(session) else { return }
            self.syncIndexSession(session)
            if let disk = self.diskIndex {
                self.performDiskWrite(session: session, disk: disk) { d in
                    try d.rename(from: oldName, to: newName, text: text, size: size, mtimeNs: mtimeNs)
                }
            } else {
                self.index.forget(oldName)
                self.index.update(filename: newName, text: text, modified: fileMeta?.modified ?? modified)
            }
        }
    }

    private func deliverOnMain(session: VaultSession, _ body: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard self.isCurrent(session) else { return }
                body()
            }
        }
    }

    private func deliverWriteGateReply(session: VaultSession, _ body: @escaping @MainActor () -> Void) {
        guard isCurrent(session) else { return }
        let replyID = pendingWriteReplies.withLock { state -> UInt64 in
            state.nextID &+= 1
            let id = state.nextID
            state.entries.append(PendingWriteReply(id: id, session: session, body: body))
            return id
        }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.deliverWriteGateReply(id: replyID)
            }
        }
    }

    @MainActor
    private func deliverWriteGateReply(id: UInt64) {
        let entry: PendingWriteReply? = pendingWriteReplies.withLock { state in
            guard let idx = state.entries.firstIndex(where: { $0.id == id }) else { return nil }
            return state.entries.remove(at: idx)
        }
        guard let entry, isCurrent(entry.session) else { return }
        entry.body()
    }

    @MainActor
    private func deliverAllPendingWriteGateReplies() {
        while true {
            let next: PendingWriteReply? = pendingWriteReplies.withLock { state in
                state.entries.isEmpty ? nil : state.entries.removeFirst()
            }
            guard let next else { return }
            guard isCurrent(next.session) else { continue }
            next.body()
        }
    }

    // MARK: - Listing (indexQueue)

    public struct Snapshot: Sendable {
        public var rows: [SwitcherRow]
        public var total: Int
        public var query: String

        public init(rows: [SwitcherRow], total: Int, query: String) {
            self.rows = rows
            self.total = total
            self.query = query
        }
    }

    /// Runs a latest-only, paginated ⌘P query on `indexQueue` (222, 225, PLAN-0.8.0 D6).
    ///
    /// - Only refreshes from disk when `refresh` is `true` (switcher open / external vault change)
    ///   or the index has not been built yet for this session — never on a search keystroke.
    /// - Drops superseded generations before running, mid-scan, and before delivering on `@MainActor`.
    public func queryNotes(
        query: String,
        generation: Int,
        state: AppState,
        current: String?,
        order: Settings.NoteOrder = .modified,
        refresh: Bool = false,
        pageSize: Int = NoteIndex.pageSize,
        completion: @escaping @MainActor (NoteIndex.Page) -> Void
    ) {
        let session = currentSession
        let epoch: UInt64? = queryFence.withLock { fence -> UInt64? in
            if fence.sessionID != session.id {
                fence.sessionID = session.id
                fence.generation = generation
            } else if generation < fence.generation {
                return nil
            } else {
                fence.generation = generation
            }
            fence.epoch &+= 1
            return fence.epoch
        }
        guard let epoch else { return }

        indexQueue.async {
            guard self.isQueryActive(session: session, generation: generation, epoch: epoch) else { return }
            self.syncIndexSession(session)

            let page: NoteIndex.Page?
            if let disk = self.diskIndex {
                // D3 + §7: with the SQLite index active, ⌘P never runs a blocking full-vault
                // refresh on open. If ⌘P opens before launch reconcile has even listed a brand-new
                // vault, kick off background reconcile now (its directory listing populates titles
                // immediately and indexes bodies in batches off-main).
                if disk.totalNotes == 0 && !self.isReconcileInFlight && self.lastReconcileCompletedAt == nil {
                    let cancelEpoch = self.reconcileCancelEpoch.withLock { $0 }
                    self.beginReconcileOnIndexQueue(
                        session: session,
                        cancelEpoch: cancelEpoch,
                        onProgress: nil,
                        completion: nil
                    )
                }
                guard self.isQueryActive(session: session, generation: generation, epoch: epoch) else { return }
                var candidate = disk.beginQuery(
                    query: query,
                    generation: generation,
                    state: state,
                    current: current,
                    order: order,
                    pageSize: pageSize,
                    shouldCancel: { !self.isQueryActive(session: session, generation: generation, epoch: epoch) }
                )
                if disk.corrupted {
                    if self.recoverCorruptDiskIndex(session: session, disk: disk, startReconcile: true),
                       self.isQueryActive(session: session, generation: generation, epoch: epoch) {
                        candidate = disk.beginQuery(
                            query: query,
                            generation: generation,
                            state: state,
                            current: current,
                            order: order,
                            pageSize: pageSize,
                            shouldCancel: { !self.isQueryActive(session: session, generation: generation, epoch: epoch) }
                        )
                    } else {
                        candidate = nil
                    }
                }
                page = candidate
            } else {
                if refresh || !self.indexHasRefreshed {
                    if (try? self.index.refresh(vault: session.url, availabilityOf: self.availabilityOf)) != nil {
                        self.indexHasRefreshed = true
                    }
                }
                guard self.isQueryActive(session: session, generation: generation, epoch: epoch) else { return }
                page = self.index.beginQuery(
                    query: query,
                    generation: generation,
                    state: state,
                    current: current,
                    order: order,
                    pageSize: pageSize,
                    shouldCancel: { !self.isQueryActive(session: session, generation: generation, epoch: epoch) }
                )
            }
            guard let page else { return }
            guard self.isQueryActive(session: session, generation: generation, epoch: epoch) else { return }
            self.deliverOnMain(session: session) {
                guard self.isQueryActive(session: session, generation: generation, epoch: epoch) else { return }
                completion(page)
            }
        }
    }

    /// Slices the next page from the frozen empty-query list for `generation` (225).
    public func nextNotesPage(
        generation: Int,
        offset: Int,
        pageSize: Int = NoteIndex.pageSize,
        completion: @escaping @MainActor (NoteIndex.Page) -> Void
    ) {
        let session = currentSession
        let activeEpoch: UInt64? = queryFence.withLock { fence -> UInt64? in
            guard fence.sessionID == session.id, fence.generation == generation else { return nil }
            return fence.epoch
        }
        guard let activeEpoch else { return }

        indexQueue.async {
            guard self.isQueryActive(session: session, generation: generation, epoch: activeEpoch) else { return }
            self.syncIndexSession(session)
            let page: NoteIndex.Page?
            if let disk = self.diskIndex {
                let candidate = disk.nextPage(generation: generation, offset: offset, pageSize: pageSize)
                if disk.corrupted {
                    _ = self.recoverCorruptDiskIndex(session: session, disk: disk, startReconcile: true)
                    page = nil
                } else {
                    page = candidate
                }
            } else {
                page = self.index.nextPage(generation: generation, offset: offset, pageSize: pageSize)
            }
            guard let page else { return }
            self.deliverOnMain(session: session) {
                guard self.isQueryActive(session: session, generation: generation, epoch: activeEpoch) else { return }
                completion(page)
            }
        }
    }

    /// Refreshes the index and returns the switcher's rows for `query`, on `indexQueue` so a slow
    /// search never stalls a pending save (222).
    public func rows(
        query: String,
        state: AppState,
        current: String?,
        order: Settings.NoteOrder = .modified,
        refresh: Bool = true,
        completion: @escaping @MainActor (Snapshot) -> Void
    ) {
        let session = currentSession
        indexQueue.async {
            guard self.isCurrent(session) else { return }
            self.syncIndexSession(session)
            if let disk = self.diskIndex {
                if refresh {
                    self.performDiskWrite(session: session, disk: disk) { d in
                        try d.reconcileAll(vault: session.url, availabilityOf: self.availabilityOf)
                    }
                    self.lastReconcileCompletedAt = Date()
                }
                guard self.isCurrent(session) else { return }
                var page = disk.beginQuery(
                    query: query,
                    generation: 0,
                    state: state,
                    current: current,
                    order: order,
                    pageSize: max(1, disk.totalNotes)
                )
                if disk.corrupted {
                    if self.recoverCorruptDiskIndex(session: session, disk: disk, startReconcile: false) {
                        _ = try? disk.reconcileAll(vault: session.url, availabilityOf: self.availabilityOf)
                        page = disk.beginQuery(
                            query: query,
                            generation: 0,
                            state: state,
                            current: current,
                            order: order,
                            pageSize: max(1, disk.totalNotes)
                        )
                    } else {
                        page = nil
                    }
                }
                let rows = page?.rows ?? []
                let total = disk.totalNotes
                self.deliverOnMain(session: session) {
                    completion(Snapshot(rows: rows, total: total, query: query))
                }
                return
            }
            if refresh {
                if (try? self.index.refresh(vault: session.url, availabilityOf: self.availabilityOf)) != nil {
                    self.indexHasRefreshed = true
                }
            }
            guard self.isCurrent(session) else { return }
            let rows = self.index.rows(query: query, state: state, current: current, order: order)
            let total = self.index.filenames.count
            self.deliverOnMain(session: session) {
                completion(Snapshot(rows: rows, total: total, query: query))
            }
        }
    }

    /// Every note filename currently in the vault, from directory listing alone — never reading
    /// note bodies or populating `NoteIndex` at startup (223).
    public func present(completion: @escaping @MainActor (Set<String>) -> Void) {
        let session = currentSession
        indexQueue.async {
            guard self.isCurrent(session) else { return }
            let names = Set((try? VaultIO.listNotes(in: session.url))?.map(\.lastPathComponent) ?? [])
            self.deliverOnMain(session: session) { completion(names) }
        }
    }

    /// Picks the single highest-priority note to open on launch or vault switch when no
    /// `lastUsedFilename` is remembered, using filenames and directory mtimes only so startup never
    /// reads every note body in the vault (223). Matches `NoteIndex.rows(query: "")` ordering.
    public func mostRecentFilename(
        state: AppState,
        order: Settings.NoteOrder = .modified,
        completion: @escaping @MainActor (String?) -> Void
    ) {
        let session = currentSession
        indexQueue.async {
            guard self.isCurrent(session) else { return }
            let entries = (try? VaultIO.listNotesWithModified(in: session.url)) ?? []
            var best: (filename: String, activity: Date, pinned: Bool)?
            for entry in entries {
                let noteState = state.note(entry.filename)
                let activity = NoteOrdering.activity(
                    order,
                    filename: entry.filename,
                    modified: entry.modified,
                    lastOpened: noteState.lastOpened
                )
                let pinned = noteState.isPinned
                if let current = best {
                    let wins: Bool
                    if pinned != current.pinned {
                        wins = pinned
                    } else if activity != current.activity {
                        wins = activity > current.activity
                    } else {
                        wins = entry.filename > current.filename
                    }
                    if wins { best = (entry.filename, activity, pinned) }
                } else {
                    best = (entry.filename, activity, pinned)
                }
            }
            let winner = best?.filename
            self.deliverOnMain(session: session) { completion(winner) }
        }
    }

    // MARK: - Reading (writeQueue for single-note I/O, downloads for iCloud polls)

    public enum LoadResult: Sendable {
        case loaded(text: String, hash: String)
        /// The note is an iCloud placeholder. The caller shows "downloading…" and calls
        /// `download(_:)`; it must not simply read the file, which would block for seconds.
        case downloading(logicalSize: Int)
        case missing
        case failed(String)
    }

    public func load(_ filename: String, completion: @escaping @MainActor (LoadResult) -> Void) {
        let session = currentSession
        load(filename, in: session, completion: completion)
    }

    private func load(
        _ filename: String,
        in session: VaultSession,
        completion: @escaping @MainActor (LoadResult) -> Void
    ) {
        writeQueue.async {
            guard self.isCurrent(session) else { return }
            let url = session.url.appendingPathComponent(filename)
            let result: LoadResult
            switch self.availabilityOf(url) {
            case .missing:
                result = .missing
            case .evicted(let size):
                result = .downloading(logicalSize: size)
            case .available:
                do {
                    let (text, hash) = try VaultIO.loadText(url)
                    let meta = VaultIO.fileMetadata(of: url)
                    self.enqueueIndexUpdate(
                        session: session, filename: filename, text: text, modified: Date(), fileMeta: meta
                    )
                    result = .loaded(text: text, hash: hash)
                } catch {
                    result = .failed(String(describing: error))
                }
            }
            self.deliverOnMain(session: session) { completion(result) }
        }
    }

    /// Asks iCloud for an evicted note on `downloads` (86), fenced by the vault session captured
    /// when the download started so a vault switch mid-download never reads from or replies into
    /// the new vault (222).
    public func download(_ filename: String, completion: @escaping @MainActor (LoadResult) -> Void) {
        let session = currentSession
        let url = session.url.appendingPathComponent(filename)
        downloads.async {
            guard self.isCurrent(session) else { return }
            do {
                try self.materialize(url)
            } catch {
                self.deliverOnMain(session: session) { completion(.failed(String(describing: error))) }
                return
            }
            guard self.isCurrent(session) else { return }
            self.load(filename, in: session, completion: completion)
        }
    }

    /// What is on disk right now, without materialising anything (10, 105).
    public enum DiskState: Sendable {
        case available(hash: String)
        case evicted
        case missing
        case unreadable
    }

    public func diskState(_ filename: String, completion: @escaping @MainActor (DiskState) -> Void) {
        let session = currentSession
        writeQueue.async {
            guard self.isCurrent(session) else { return }
            let url = session.url.appendingPathComponent(filename)
            let state: DiskState
            switch self.availabilityOf(url) {
            case .missing:
                state = .missing
            case .evicted:
                state = .evicted
            case .available:
                if let data = try? VaultIO.readWithoutMaterializing(url) {
                    state = .available(hash: ContentHash.of(data))
                } else {
                    state = .unreadable
                }
            }
            self.deliverOnMain(session: session) { completion(state) }
        }
    }

    /// iCloud's own unresolved conflict versions of a note, written out as ordinary siblings (105).
    public func harvestConflicts(_ filename: String, completion: @escaping @MainActor ([String]) -> Void) {
        let session = currentSession
        writeQueue.async {
            guard self.isCurrent(session) else { return }
            let url = session.url.appendingPathComponent(filename)
            let writtenURLs = VaultIO.harvestConflictVersions(of: url)
            let written = writtenURLs.map(\.lastPathComponent)
            if !writtenURLs.isEmpty {
                var needsRefresh = false
                let now = Date()
                for siblingURL in writtenURLs {
                    if let loaded = try? VaultIO.loadText(siblingURL) {
                        let meta = VaultIO.fileMetadata(of: siblingURL)
                        self.enqueueIndexUpdate(
                            session: session,
                            filename: siblingURL.lastPathComponent,
                            text: loaded.text,
                            modified: now,
                            fileMeta: meta
                        )
                    } else {
                        needsRefresh = true
                    }
                }
                if needsRefresh {
                    self.indexQueue.async {
                        guard self.isCurrent(session) else { return }
                        self.syncIndexSession(session)
                        if self.diskIndex != nil {
                            for siblingURL in writtenURLs {
                                if let activeDisk = self.diskIndex {
                                    self.performDiskWrite(session: session, disk: activeDisk) { d in
                                        try d.reconcilePath(
                                            siblingURL.lastPathComponent, in: session.url, availabilityOf: self.availabilityOf
                                        )
                                    }
                                }
                            }
                        } else {
                            _ = try? self.index.refresh(vault: session.url, availabilityOf: self.availabilityOf)
                        }
                    }
                }
            }
            self.deliverOnMain(session: session) { completion(written) }
        }
    }

    // MARK: - Writing (writeQueue)

    public enum WriteResult: Sendable {
        case written(hash: String)
        case conflicted(sibling: String, hash: String)
        case failed(String)
    }

    public func write(
        text: String,
        to filename: String,
        expectedHash: String?,
        completion: @escaping @MainActor (WriteResult) -> Void
    ) {
        let session = currentSession
        writeQueue.async {
            let url = session.url.appendingPathComponent(filename)
            let result: WriteResult
            do {
                switch try VaultIO.write(text: text, to: url, expectedHash: expectedHash) {
                case .written(let hash):
                    let meta = VaultIO.fileMetadata(of: url)
                    self.enqueueIndexUpdate(
                        session: session, filename: filename, text: text, modified: Date(), fileMeta: meta
                    )
                    result = .written(hash: hash)
                case .conflicted(let sibling, let hash):
                    let meta = VaultIO.fileMetadata(of: sibling)
                    self.enqueueIndexUpdate(
                        session: session,
                        filename: sibling.lastPathComponent,
                        text: text,
                        modified: Date(),
                        fileMeta: meta
                    )
                    result = .conflicted(sibling: sibling.lastPathComponent, hash: hash)
                }
            } catch {
                result = .failed(String(describing: error))
            }
            self.deliverWriteGateReply(session: session) { completion(result) }
        }
    }

    /// Waits for everything already enqueued on `writeQueue` to finish, never waiting on searches
    /// or index scans (62, 140, 222).
    ///
    /// - Returns: `true` if `writeQueue` drained within `timeout`, `false` if it timed out.
    ///   Callers moving the vault must stop the move when this returns `false` (222).
    @discardableResult
    public func drain(timeout: TimeInterval = 2) -> Bool {
        let finished = DispatchSemaphore(value: 0)
        writeQueue.async { finished.signal() }
        let ok = finished.wait(timeout: .now() + max(0, timeout)) == .success
        if ok, Thread.isMainThread {
            MainActor.assumeIsolated { self.deliverAllPendingWriteGateReplies() }
        }
        return ok
    }

    // MARK: - Creating and deleting (writeQueue)

    public func create(
        text: String,
        completion: @escaping @MainActor (Result<(filename: String, hash: String), any Error>) -> Void
    ) {
        let session = currentSession
        writeQueue.async {
            let result: Result<(filename: String, hash: String), any Error>
            do {
                let created = try VaultIO.createExclusive(text: text, in: session.url)
                let meta = VaultIO.fileMetadata(of: session.url.appendingPathComponent(created.filename))
                self.enqueueIndexUpdate(
                    session: session, filename: created.filename, text: text, modified: Date(), fileMeta: meta
                )
                result = .success(created)
            } catch {
                result = .failure(error)
            }
            self.deliverWriteGateReply(session: session) { completion(result) }
        }
    }

    // MARK: - Renaming (writeQueue)

    public enum RenameResult: Sendable {
        case renamed(to: String)
        case declined
        case failed(String)
    }

    public func rename(
        _ filename: String,
        to newName: String,
        text: String,
        completion: @escaping @MainActor (RenameResult) -> Void
    ) {
        let session = currentSession
        writeQueue.async {
            let result = self.performRenameOnWriteQueue(
                session: session, filename: filename, to: newName, text: text
            )
            self.deliverWriteGateReply(session: session) { completion(result) }
        }
    }

    public func renameFollowingTitle(
        _ filename: String,
        title: String,
        text: String,
        completion: @escaping @MainActor (RenameResult) -> Void
    ) {
        let session = currentSession
        writeQueue.async {
            let existing = Set(
                (try? VaultIO.listNotes(in: session.url))?.map(\.lastPathComponent) ?? []
            )
            guard let wanted = NoteNaming.rename(
                current: filename, title: title, existing: existing
            ) else {
                self.deliverWriteGateReply(session: session) { completion(.declined) }
                return
            }
            let result = self.performRenameOnWriteQueue(
                session: session, filename: filename, to: wanted, text: text
            )
            self.deliverWriteGateReply(session: session) { completion(result) }
        }
    }

    private func performRenameOnWriteQueue(
        session: VaultSession, filename: String, to newName: String, text: String
    ) -> RenameResult {
        let source = session.url.appendingPathComponent(filename)
        let destination = session.url.appendingPathComponent(newName)
        var result: RenameResult = .declined

        guard filename != newName,
              FileManager.default.fileExists(atPath: source.path),
              !FileManager.default.fileExists(atPath: destination.path)
        else {
            return .declined
        }

        var coordinationError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(
            writingItemAt: source, options: .forMoving,
            writingItemAt: destination, options: .forReplacing,
            error: &coordinationError
        ) { from, to in
            do {
                coordinator.item(at: from, willMoveTo: to)
                try FileManager.default.moveItem(at: from, to: to)
                coordinator.item(at: from, didMoveTo: to)
                let meta = VaultIO.fileMetadata(of: destination)
                self.enqueueIndexRename(
                    session: session,
                    from: filename,
                    to: newName,
                    text: text,
                    modified: Date(),
                    fileMeta: meta
                )
                result = .renamed(to: newName)
            } catch {
                result = .failed(String(describing: error))
            }
        }
        if let coordinationError {
            result = .failed(coordinationError.localizedDescription)
        }
        return result
    }

    public enum RenameProbeResult: Equatable, Sendable {
        /// Original is still gone and exactly one candidate matches `hash`.
        case renamed(String)
        /// Original is still gone and no unique candidate matches `hash`.
        case missing
        /// Original is present on disk (e.g. an ordinary burst elsewhere, or a concurrent write
        /// recreated it before the scan finished), so do neither a repoint nor a delete reaction.
        case originalPresent
    }

    /// Where a note went when something outside Pane renamed it (103).
    ///
    /// Runs the bulk candidate hash scan on `scanQueue` rather than `writeQueue` so a large
    /// FSEvents burst never blocks pending saves or the two-second quit drain, then revalidates the
    /// single result on `writeQueue` so a concurrent write that recreated `filename` cannot be
    /// contradicted by a stale scan (222).
    public func findRenamed(
        of filename: String,
        among candidates: [String],
        matching hash: String,
        completion: @escaping @MainActor (RenameProbeResult) -> Void
    ) {
        let session = currentSession
        scanQueue.async {
            guard self.isCurrent(session) else { return }
            let originalURL = session.url.appendingPathComponent(filename)
            guard self.availabilityOf(originalURL) == .missing else {
                self.deliverOnMain(session: session) { completion(.originalPresent) }
                return
            }

            var hashes: [String: String] = [:]
            for name in candidates where name != filename && NoteFilename.isNoteFile(name) {
                guard self.isCurrent(session) else { return }
                let url = session.url.appendingPathComponent(name)
                guard self.availabilityOf(url) == .available,
                      let data = try? VaultIO.readWithoutMaterializing(url)
                else { continue }
                hashes[name] = ContentHash.of(data)
            }

            guard self.isCurrent(session) else { return }
            let matched = VaultSync.renameTarget(
                of: filename, originalIsMissing: true, candidates: hashes, baselineHash: hash
            )

            self.writeQueue.async {
                guard self.isCurrent(session) else { return }
                guard self.availabilityOf(originalURL) == .missing else {
                    self.deliverOnMain(session: session) { completion(.originalPresent) }
                    return
                }
                if let matched {
                    let matchedURL = session.url.appendingPathComponent(matched)
                    if self.availabilityOf(matchedURL) == .available,
                       let data = try? VaultIO.readWithoutMaterializing(matchedURL),
                       ContentHash.of(data) == hash {
                        self.deliverOnMain(session: session) { completion(.renamed(matched)) }
                        return
                    }
                }
                self.deliverOnMain(session: session) { completion(.missing) }
            }
        }
    }

    /// Moves a note into Recently Deleted rather than unlinking it (20, 35, 56). Answers with the
    /// name it is stored under there, which is what Undo restores (244), or nil if it did not move.
    public func delete(_ filename: String, completion: @escaping @MainActor (String?) -> Void) {
        let session = currentSession
        writeQueue.async {
            var stored: String?
            if let store = self.deletedStore {
                self.deletedStoreLock.lock()
                stored = (try? RecentlyDeleted.accept(filename, from: session.url, into: store))?.storedName
                self.deletedStoreLock.unlock()
            }
            if stored != nil { self.enqueueIndexForget(session: session, filename: filename) }
            self.deliverWriteGateReply(session: session) { [stored] in completion(stored) }
        }
    }

    /// Keeps the buffer's text in Recently Deleted for a note already gone from the vault (117).
    public func keepDeleted(_ filename: String, text: String, completion: @escaping @MainActor (Bool) -> Void) {
        let session = currentSession
        writeQueue.async {
            var ok = false
            if let store = self.deletedStore {
                self.deletedStoreLock.lock()
                ok = (try? RecentlyDeleted.keep(text, as: filename, into: store)) != nil
                self.deletedStoreLock.unlock()
            }
            self.enqueueIndexForget(session: session, filename: filename)
            self.deliverOnMain(session: session) { completion(ok) }
        }
    }

    /// Drops a note from the index without touching any file — it is already gone from the vault.
    public func forgetIndexed(_ filename: String, completion: @escaping @MainActor () -> Void) {
        let session = currentSession
        indexQueue.async {
            guard self.isCurrent(session) else { return }
            self.syncIndexSession(session)
            if let disk = self.diskIndex {
                self.performDiskWrite(session: session, disk: disk) { d in
                    try d.forget(filename)
                }
            } else {
                self.index.forget(filename)
            }
            self.deliverOnMain(session: session) { completion() }
        }
    }

    // MARK: - Recently Deleted

    public func deletedRows(completion: @escaping @MainActor ([SwitcherRow]) -> Void) {
        let session = currentSession
        deletedQueue.async {
            guard self.isCurrent(session) else { return }
            let now = Date()
            guard let store = self.deletedStore else {
                self.deliverOnMain(session: session) { completion([]) }
                return
            }
            self.deletedStoreLock.lock()
            let records = RecentlyDeleted.list(in: store)
            self.deletedStoreLock.unlock()

            var rows: [SwitcherRow] = []
            for record in records {
                let url = store.appendingPathComponent(record.storedName)
                var text = ""
                if self.availabilityOf(url) == .available,
                   let loaded = try? VaultIO.loadText(url) {
                    text = loaded.text
                }
                let summary = MarkdownDocument.summary(of: text)
                rows.append(
                    SwitcherRow(
                        filename: record.storedName,
                        title: summary.title.isEmpty ? record.originalName : summary.title,
                        time: NoteOrdering.relativeTime(record.deletedAt, now: now),
                        preview: summary.preview
                    )
                )
            }
            self.deliverOnMain(session: session) { completion(rows) }
        }
    }

    public func restoreDeleted(_ storedName: String, completion: @escaping @MainActor (String?) -> Void) {
        let session = currentSession
        writeQueue.async {
            var restored: String?
            if let store = self.deletedStore {
                self.deletedStoreLock.lock()
                restored = try? RecentlyDeleted.restore(storedName, from: store, into: session.url)
                self.deletedStoreLock.unlock()
            }
            if let restored {
                let url = session.url.appendingPathComponent(restored)
                if self.availabilityOf(url) == .available, let loaded = try? VaultIO.loadText(url) {
                    let meta = VaultIO.fileMetadata(of: url)
                    self.enqueueIndexUpdate(
                        session: session, filename: restored, text: loaded.text, modified: Date(), fileMeta: meta
                    )
                } else {
                    self.indexQueue.async {
                        guard self.isCurrent(session) else { return }
                        self.syncIndexSession(session)
                        if let disk = self.diskIndex {
                            self.performDiskWrite(session: session, disk: disk) { d in
                                try d.reconcilePath(
                                    restored, in: session.url, availabilityOf: self.availabilityOf
                                )
                            }
                        } else {
                            _ = try? self.index.refresh(vault: session.url, availabilityOf: self.availabilityOf)
                        }
                    }
                }
            }
            self.deliverOnMain(session: session) { completion(restored) }
        }
    }

    public func forgetDeleted(_ storedName: String, completion: @escaping @MainActor (Bool) -> Void) {
        let session = currentSession
        writeQueue.async {
            var ok = false
            if let store = self.deletedStore {
                self.deletedStoreLock.lock()
                ok = (try? RecentlyDeleted.forget(storedName, from: store)) != nil
                self.deletedStoreLock.unlock()
            }
            self.deliverOnMain(session: session) { completion(ok) }
        }
    }

    public func purgeDeleted(keepingDays days: Int) {
        deletedQueue.async {
            guard let store = self.deletedStore else { return }
            self.deletedStoreLock.lock()
            _ = RecentlyDeleted.purge(in: store, keepingDays: days)
            self.deletedStoreLock.unlock()
        }
    }

    // MARK: - Menu titles (indexQueue)

    /// Returns titles ONLY for the requested `filenames` (the pinned notes shown in the menu bar),
    /// never copying or scanning the rest of the vault (222, 223).
    public func titles(
        for filenames: Set<String>,
        refreshing: Set<String> = [],
        completion: @escaping @MainActor ([String: String]) -> Void
    ) {
        let session = currentSession
        if filenames.isEmpty {
            deliverOnMain(session: session) { completion([:]) }
            return
        }
        indexQueue.async {
            guard self.isCurrent(session) else { return }
            self.syncIndexSession(session)
            var map: [String: String] = [:]
            map.reserveCapacity(filenames.count)
            for name in filenames {
                guard self.isCurrent(session) else { return }
                if !refreshing.contains(name) {
                    if let disk = self.diskIndex,
                       disk.hasIndexedEntry(for: name),
                       let title = disk.title(for: name) {
                        map[name] = title
                        continue
                    } else if self.diskIndex == nil, let cached = self.index.record(name) {
                        map[name] = cached.title
                        continue
                    }
                }
                let url = session.url.appendingPathComponent(name)
                switch self.availabilityOf(url) {
                case .available:
                    if let loaded = try? VaultIO.loadText(url) {
                        map[name] = MarkdownDocument.title(
                            of: loaded.text, maxLength: MarkdownDocument.summaryLimit
                        )
                    }
                case .evicted:
                    if let fallback = NoteFilename.title(from: name) {
                        map[name] = fallback
                    }
                case .missing:
                    break
                }
            }
            self.deliverOnMain(session: session) { completion(map) }
        }
    }
}
