import AppKit
import Foundation
import PaneKit

/// One pane: a window, a web view, and the note currently in it.
///
/// Deliberately not a singleton and deliberately not "the editor" — decision 14 says a note is an
/// independently ownable pane, and the way that survives contact with a v0.1 that shows one pane is
/// for this type to hold no static state and know nothing about how many of it exist. Everything it
/// needs — the vault, the shared state file — is handed in.
@MainActor
final class PaneController: NSObject {

    /// What the pane is telling the user about itself, in one line above the editor.
    ///
    /// The design record never drew any of these (the brief says so out loud), so they are built here
    /// against decision 22's chrome rules: one row, no button that has to be dismissed before typing
    /// resumes, and nothing that looks like an error — because in two of the three cases nothing
    /// went wrong.
    enum Banner {
        case conflict
        case downloading
        case problem(String)

        var kind: String {
            switch self {
            case .conflict: return "conflict"
            case .downloading: return "downloading"
            case .problem: return "problem"
            }
        }

        var text: String {
            switch self {
            case .conflict:
                // Decision 76: the name of the thing that happened, and nothing after it.
                //
                // This used to go on to print the sibling's filename, and **the filename was the
                // half that got cut**: decision 2's names are long by construction and the conflict
                // stamp doubles them, so a 434pt pane rendered "…Your version is in
                // 2026-08-23-1002…" — all of the prose and none of the payload. Seen the first time
                // the banner ever fired for real.
                //
                // Nothing is lost by dropping it. The pane is already editing the sibling
                // (decision 25), so your text is on screen; ⌥⌘R reveals the file it is in; and the
                // switcher lists both. A row that cannot fit the fact it is carrying is better off
                // carrying the state instead.
                return "This note changed elsewhere."
            case .downloading:
                return "Downloading from iCloud…"
            case .problem(let message):
                return message
            }
        }
    }

    let panel = PanePanel()
    let editor = EditorWebView(frame: .zero)

    private let vault: VaultService
    private let state: StateStore
    private let settings: SettingsStore

    /// Called when pins change, so the menu bar's pinned section can be rebuilt.
    var onPinsChanged: (() -> Void)?
    /// Called when the vault turns out to be gone (decision 13).
    var onVaultMissing: (() -> Void)?
    /// Called by ⌘K's Settings… row. The window belongs to the app, not to a pane — decision 16 —
    /// so the pane asks rather than owning one.
    var onOpenSettings: (() -> Void)?
    /// Called every time the pane is summoned. The release check hangs off this rather than off
    /// launch (decision 136): a summon is a keypress, so there is somebody at the keyboard.
    var onSummoned: (() -> Void)?

    private var paneID: UUID

    // MARK: Buffer

    private(set) var currentFilename: String?
    private var bufferText = ""
    /// Hash of the bytes we believe are on disk. `nil` means "we have not read this file yet", which
    /// `VaultSync.react` treats differently from "we read it and it was empty".
    private var baselineHash: String?

    /// The buffer hashed the way `VaultIO.write` will store it — trailing newline normalised.
    ///
    /// Every comparison between the buffer and `baselineHash` must go through this. `baselineHash`
    /// holds the hash of what is on disk, and what goes on disk is normalised (decision 10), so a
    /// raw `ContentHash.of(bufferText)` differs from it by exactly one newline on most notes. The
    /// guard in `flush` would then never match, and the pane would rewrite the file every 500 ms for
    /// as long as it was open.
    private var bufferHash: String {
        ContentHash.of(MarkdownDocument.normalizeTrailingNewline(bufferText))
    }

    private struct QueuedWrite {
        var filename: String
        var text: String
        var hash: String
        var diskHash: String?
    }

    private var writeTimer: DispatchWorkItem?
    /// The write currently executing on `writeQueue`, kept until its completion arrives so a
    /// concurrent `open` / `adopt` or non-current `delete` can reconcile against it (222).
    private var inFlightWrite: QueuedWrite?
    /// True while a rename holds the write gate via `holdingTheWriteGate`.
    private var isHoldingWriteGate = false
    private var isWriting: Bool { inFlightWrite != nil || isHoldingWriteGate }
    /// Writes requested while another write or rename holds `isWriting`. Captures filename, text,
    /// hash, and expected disk hash so typing V2 during V1 and pressing ⌘N still writes V2 to the
    /// departing note using V1's returned hash (222).
    private var queuedWrites: [QueuedWrite] = []
    /// Manual rename (⌘K → Rename File…) deferred until pending writes for that note land so a
    /// queued V2 never runs behind the rename and recreates the old filename (103, 222).
    private var pendingManualRename: (filename: String, newName: String, text: String)?

    /// Tracks the source note across the modal Rename File dialog so an automatic or external
    /// rename during `runModal()` updates the target and a delete/conflict/vault switch cancels it (222).
    private var activeRenameDialogFilename: String?

    /// A note that has been asked for but not yet written — no file, no name, no state entry.
    ///
    /// ⌘N used to create the file immediately, and decision 2 freezes a filename at creation from
    /// whatever the first line says at that moment. On a note that does not exist yet the first line
    /// says nothing, so **every note anyone ever made with ⌘N was called `untitled` for life** — the
    /// "first few words" half of the scheme had never once run — and a note started and then
    /// abandoned left a permanent zero-length file behind it.
    ///
    /// Decision 2 is untouched by this: the name is still frozen at creation and still never
    /// changes. Creation simply moves from the keystroke that asks for a note to the first write of
    /// one, which is the first moment there is anything to name it after. It also means a note you
    /// asked for and did not write in leaves nothing at all, which is what it should have done.
    private var isDraft = false

    /// Pending draft creations keyed by `draftGeneration`, storing the latest text typed into
    /// each draft before creation finishes or the user departs via ⌘N (222).
    private var materialisingDrafts: [Int: String] = [:]

    /// Follow-up writes for drafts whose user moved on while `vault.create` was in flight, so
    /// `flushAndDrain` waits for their tail edits and recovery keeps their text if needed (222).
    private var detachedWrites: [UUID: String] = [:]

    /// Incremented whenever the pane enters a new draft or adopts a note, so each draft tracks
    /// its own creation independently and never drops or blocks another draft's save (222).
    private var draftGeneration = 0

    /// Set when `enqueueDelete` clears the current note into a blank draft during `flushAndDrain`,
    /// so a rejected drain only reopens a note for that delete-created draft (never over ⌘N) (222).
    private var deleteCreatedDraftGeneration: Int?

    /// True while `flushAndDrain` is synchronously draining writes (quit / vault switch / Move
    /// Notes) so callbacks never pop modal alerts or enqueue loads mid-move (222).
    private var isDraining = false

    /// Set when any write or draft creation fails during `flushAndDrain`, so even a detached
    /// pending-delete save failure reports `.failed` rather than `.drained` (222).
    private var writeFailedDuringDrain = false

    /// Filenames with `vault.delete` in flight, so a concurrent `flushAndDrain` cannot enqueue a
    /// write behind the delete and recreate the file (56, 222).
    private var deletingFilenames: Set<String> = []

    /// Notes awaiting deletion once an in-flight write or rename finishes saving the exact bytes
    /// captured when ⌃X ran (56, 222).
    private var pendingDeletes: [VaultSync.PendingDelete] = []

    /// Deferred-delete snapshots whose save failed after the pane already moved to another note
    /// or draft; retained until retried or recovered into a chosen vault so their text is never
    /// dropped (222).
    private var failedPendingDeletes: [VaultSync.PendingDelete] = []

    /// Unsaved-recovery snapshots whose exclusive create failed during recovery; retained for
    /// retry or another recovery pass (222).
    private var failedRecoveries: [UnsavedRecovery] = []

    /// Edits typed into the editor while a delete of that note is still in flight; cleared if the
    /// delete succeeds, or saved/reconciled if the delete or pre-delete write fails (222).
    private var postDeleteEdits: [String: (text: String, expectedHash: String?)] = [:]

    /// Recovery snapshots currently being created on `writeQueue` (`sourceFilename == nil`), kept
    /// until completion so a timed-out drain followed by missing-vault recovery never loses them (222).
    private var inFlightRecoveries: [UUID: UnsavedRecovery] = [:]

    /// True while an automatic post-switch `openLastUsedNote()` is loading; cancelled if the user
    /// begins typing into the blank draft first so their text is never overwritten (222).
    private var pendingVaultSwitchOpen = false

    /// Token of the currently displayed `.downloading` banner raised by an automatic reopen, so
    /// cancelling or completing an older download never hides a newer download's or error's banner (222).
    private var automaticDownloadBannerToken: UUID?

    /// Non-zero while `prepareForVaultSwitch` / `adoptAutomaticReopen` has paused keyboard routing
    /// to WebContent, preventing earlier `loadNote` completions from restoring focus mid-pause (222).
    private var inputPauseCount = 0

    /// Vault session whose rows WebContent has finished rendering in the switcher; nil across a
    /// vault switch until `sendRows`'s `showNotes` JS evaluation completes (222).
    private var switcherSessionID: UUID?

    /// Vault session whose Recently Deleted rows WebContent has finished rendering; nil across a
    /// vault switch until `showDeleted`'s JS evaluation completes (222).
    private var deletedListSessionID: UUID?

    /// Vault session whose document WebContent has finished loading in the editor; nil across a
    /// vault switch until `resetForVaultSwitch`'s clearing `loadNote` completes (222).
    private var editorSessionID: UUID?

    /// One mid-session download at a time (decision 105a). FSEvents bursts arrive in twos.
    private var isDownloadingCurrent = false

    /// The note whose filename is still following its first line (decision 103), if any.
    ///
    /// Set for a note **this pane created**, and cleared by the first of: dismiss, a note switch,
    /// quit, an external write, an external rename, or a hand rename through ⌘K. That list is the
    /// rule — the name follows only while Pane is the only thing that has touched the file and the
    /// note has not been left. Once anything else knows this file by path, renaming under it is
    /// decision 74's trap extended to a process we do not control.
    private var unsettledName: String?

    /// Carries "this note was just created here" across the async `open` that follows a create.
    /// `adopt` is shared by every way into a note, and only this one starts the name unsettled.
    private var pendingCreatedName: String?

    /// The caret offset the editor last reported, whether or not there is a file to record it under.
    ///
    /// `recordCaret` is keyed on `currentFilename`, and a draft has none for the whole of its life
    /// — so everything typed before the first write left no caret behind, and the state entry
    /// `adoptDraft` creates started at 0. Any reload before the next keystroke then put the caret at
    /// the top of the note (decision 11 says it restores to the exact offset), and what was typed
    /// next went into the **title**, which decision 103 renames the file after.
    private var lastReportedCaret = 0

    // MARK: Layout

    private var lastContentHeight: CGFloat = PanePanel.defaultHeight
    private let autoSizeBadge = AutoSizeBadge()
    private var mouseMonitors: [Any] = []
    private var isHovered = false
    private var isCloseHovered = false
    private var switcherIsOpen = false
    private var switcherShowsDeleted = false
    private var actionsIsOpen = false
    private var actionsPaneHeight: CGFloat = 0

    /// Pane height while the switcher is open, measured by the panel rather than assumed here.
    ///
    /// This was a constant — `paneHeight(forOverlay: 54 + 430 + 34)` — and it was wrong twice over.
    /// It fed in the 54px top offset that `paneHeight(forOverlay:)` adds for itself, and it assumed
    /// a full 430px list whatever the vault held: ⌘P grew the pane to 691pt on a six-note vault and
    /// left a 370pt panel floating in the middle of it. ⌘K has reported its own height since
    /// decision 45; this is the switcher finally doing the same, which is also the last thing the
    /// two overlays did differently.
    private var switcherPaneHeight: CGFloat = 0

    init(vault: VaultService, state: StateStore, settings: SettingsStore) {
        self.vault = vault
        self.state = state
        self.settings = settings
        self.editorSessionID = vault.currentSession.id

        // Reuse the pane the last session left behind, so its remembered frames come back with it.
        if let existing = state.value.panes.first {
            paneID = existing.id
        } else {
            // **A pane that has never existed starts square, with auto-sizing off** — decision 129.
            //
            // The welcome note is 924pt at this width and the pane shows about 370, so the first
            // thing a new user meets is a note that plainly continues past the fold, ending on a tip
            // that ⇧⌘/ makes the pane follow its content. Auto-sizing on would have grown the pane to
            // the note and there would have been nothing to demonstrate; off, the feature teaches
            // itself by being switched on.
            //
            // **The guard is this branch, and it is the whole guard**: it runs only when `state.json`
            // holds no pane at all. An upgrade keeps its panes, so an existing user's auto-sizing is
            // never silently turned off by installing a new version — which would be a setting
            // changing under someone who had chosen it.
            //
            // `manualHeight` has to be set alongside the flag: `heightWanted` falls back to the
            // content height when it is nil, so `autoSizing = false` on its own is auto-sizing with
            // extra steps.
            let fresh = PaneState(
                autoSizing: false,
                manualHeight: Double(PanePanel.defaultHeight)
            )
            paneID = fresh.id
            state.update { $0.panes = [fresh] }
        }

        super.init()

        panel.delegate = self
        panel.contentView = editor
        editor.frame = panel.contentLayoutRect
        editor.autoresizingMask = [.width, .height]
        editor.delegate = self
        editor.load()

        // Offscreen from the start: the web view has to be laid out and warm before the first
        // summon, and the first summon must not be the first time anything renders.
        //
        // Through the panel rather than by setting the origin here, because "offscreen" is a state
        // the panel defends and not just a coordinate — see `PanePanel.parkBeforeFirstSummon`.
        panel.parkBeforeFirstSummon()
    }

    // MARK: - Pane state

    private var paneState: PaneState {
        get { state.value.panes.first { $0.id == paneID } ?? PaneState(id: paneID) }
        set {
            state.update { s in
                if let i = s.panes.firstIndex(where: { $0.id == paneID }) {
                    s.panes[i] = newValue
                } else {
                    s.panes.append(newValue)
                }
            }
        }
    }

    var isPinned: Bool {
        guard let currentFilename else { return false }
        return state.value.note(currentFilename).isPinned
    }

    // MARK: - Summon and dismiss

    var isVisible: Bool { panel.isSummoned }

    /// Puts a message over the note for a moment. `dwell` is for a toast that is not a receipt —
    /// see the editor's `showToast` and decision 136.
    func showToast(_ text: String, dwell: Int? = nil) {
        editor.call("showToast", dwell.map { [text, $0] as [Any] } ?? [text])
    }

    /// How long a toast that is news stays up, against a receipt's 1900 ms (decision 136).
    static let newsDwell = 5000

    /// A toast that is news about something that happened while nobody was looking (decision 176).
    /// Into a parked pane it would fade unseen, so it waits for the next summon instead.
    private var pendingNews: String?

    private func showNews(_ text: String) {
        if isVisible {
            showToast(text, dwell: Self.newsDwell)
        } else {
            pendingNews = text
        }
    }

    /// When the last toggle ran, so one press cannot be delivered twice — see the note on the menu
    /// bar's summon item. Carbon and AppKit can both hand us the same combination while the Settings
    /// window is frontmost, and two toggles in a row is a summon that immediately dismisses itself.
    private var lastToggle = Date.distantPast

    /// The hotkey. Decision 180: it reads the focus as well as whether the pane is up, and the pin
    /// plays no part.
    func toggle() {
        guard Date().timeIntervalSince(lastToggle) > 0.25 else { return }
        lastToggle = Date()

        switch HotkeyPress.resolve(
            isUp: isVisible,
            onActiveSpace: panel.isOnActiveSpace,
            hasFocus: panel.isKeyWindow,
            dismissMode: settings.value.dismissMode
        ) {
        case .summon:
            summon()
        case .bringHere:
            dismiss()
            summon()
        case .focus:
            refocus()
        case .dismiss:
            dismiss()
        }
    }

    /// The caret back in a pane that is already up, without starting a new sitting: undo history and
    /// the unsettled name (103) carry on, which a dismiss and a summon would both reset.
    private func refocus() {
        panel.makeKeyAndOrderFront(nil)
        // Above another app's floating window at the same level, which ordering alone does not do
        // for a non-activating panel.
        panel.orderFrontRegardless()
        restoreFocusIfVisible()
    }

    func summon() {
        // The active display is the one the pointer is on — Spotlight's convention, and the only
        // definition that matches where the user is looking.
        //
        // `NSScreen.main` is the fallback rather than the first choice on purpose: it means "the
        // screen with the key window", and Pane's whole trick is not owning the key window, so it
        // reports whichever display the *other* app is on. That is right often enough to hide the
        // bug and wrong exactly when the user has moved.
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen else { return }

        let frame = PanelGeometry.restore(
            remembered: paneState.frames[Self.displayKey(screen)]?.rect,
            lastSize: paneState.lastSize?.size,
            titleBarHeight: PanePanel.titleBarHeight,
            activeVisibleFrame: PanePanel.effectiveVisibleFrame(for: screen),
            defaultWidth: PanePanel.defaultWidth,
            defaultHeight: max(PanelGeometry.minimumHeight, lastContentHeight)
        )

        panel.summon(at: frame)
        // Decision 41: the chrome follows the cursor, and summoning moves the pane rather than the
        // cursor — so a pane that opens under a stationary pointer gets no `mouseenter` and would
        // sit dimmed until the mouse moved. Only Swift knows the new frame and the pointer at once.
        isHovered = isPointerOnPane(NSEvent.mouseLocation)
        editor.call("setHover", [isHovered])
        refreshCloseHover()
        // The height the note wanted may have moved while the pane was away — an external edit, or a
        // note switched from the menu bar. Reconciling here rather than waiting for the web layer's
        // next report keeps the first frame the user sees the right size.
        applyContentHeight(heightWanted)

        editor.call("setFocused", [true])
        // A summon is a new sitting with the note, and undo belongs to the sitting — see
        // `resetHistory`. Without it ⌘Z reaches back across the dismissal and can empty a note that
        // was written in one burst.
        editor.call("resetHistory")
        restoreFocusIfVisible()

        // Re-assert key status once the current event has finished.
        //
        // Summoning from the menu bar item ran inside `NSMenu`'s own tracking loop, and a menu
        // restores key status to whatever held it before when it closes — undoing the
        // `makeKeyAndOrderFront` above. The pane appeared, correctly, and then quietly did not take
        // a single keystroke, which looked like the hotkey working and the menu item being broken.
        // Idempotent on the hotkey path, which never had the problem.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.panel.isSummoned, self.inputPauseCount == 0 else { return }
            self.panel.makeKeyAndOrderFront(nil)
            self.restoreFocusIfVisible()
        }

        onSummoned?()

        if let news = pendingNews {
            pendingNews = nil
            showToast(news, dwell: Self.newsDwell)
        }

        // `isDraft` as well as the filename: a draft has no filename by design, and opening the
        // last-used note over the top of one would throw away whatever had been typed into it.
        if currentFilename == nil, !isDraft {
            openLastUsedNote()
        }

        startTrackingResizeEdge()
    }

    func dismiss() {
        flush(trigger: .dismissed)
        // Decision 103's freeze list, first entry. The write above still lands; only the *name*
        // stops following, so a note comes back on the next summon under the name you left it with.
        unsettledName = nil
        rememberFrame()
        panel.dismiss()
        editor.call("setFocused", [false])
        stopTrackingResizeEdge()

        // Hands the front back to whatever was there. Summoning never activated the app — measured:
        // `frontmostApplication` stays with the other app throughout — so in the common case this is
        // a no-op, and in the case where a click into the pane *did* activate us, it is the fix.
        if NSApp.isActive { NSApp.deactivate() }
    }

    private func rememberFrame() {
        // **`panel.screen` only — never `NSScreen.main` as a fallback.** `main` is "the screen with
        // the key window", which during a display wake is whichever monitor came back first, so a
        // pane whose own screen was momentarily nil had its frame filed under a display it had never
        // been on. Measured after one power cycle of two monitors: all four keys in `state.json`
        // held the same rect, the portrait pane's, including the main display's. Writing nothing is
        // strictly better — the frame that is already stored is still true (decision 131).
        guard let screen = panel.screen, let frame = panel.rememberedFrame else { return }
        var pane = paneState
        pane.frames[Self.displayKey(screen)] = StoredFrame(frame)
        pane.lastSize = StoredSize(frame.size)
        paneState = pane
    }

    /// The per-display key, off the display's **persistent UUID**.
    ///
    /// This read used to be `NSScreenNumber` — the `CGDirectDisplayID` — with a comment asserting
    /// that it "survives sleep and resolution changes". Measured on a two-monitor Mac 2026-09-10, it
    /// does not: one power cycle moved the two displays from 53 and 54 to 59 and 58, and the same
    /// `state.json` held 56 orphaned frames for two physical monitors. `CGDisplayCreateUUIDFromDisplayID`
    /// came back byte-identical across that cycle, which is what makes it the thing to file under.
    ///
    /// The ID is still the fallback, because a display can refuse a UUID (a virtual or captured one);
    /// a pane that forgets its size is a nuisance, and a crash is not.
    private static func displayKey(_ screen: NSScreen) -> String {
        let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
            .uint32Value ?? 0
        let identity: String
        if let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
           let string = CFUUIDCreateString(nil, uuid) as String? {
            identity = string
        } else {
            identity = "id\(id)"
        }
        return PanelGeometry.displayKey(
            uuid: identity,
            width: screen.frame.width,
            height: screen.frame.height
        )
    }

    // MARK: - Notes

    private static func hasNonWhitespace(_ text: String) -> Bool {
        text.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    private func canCompleteAutomaticOpen(originGeneration: Int) -> Bool {
        pendingVaultSwitchOpen
            && isDraft
            && draftGeneration == originGeneration
            && !Self.hasNonWhitespace(bufferText)
    }

    func openLastUsedNote(fromVaultSwitch: Bool = false) {
        if fromVaultSwitch { pendingVaultSwitchOpen = true }
        let originGeneration = draftGeneration
        if let last = state.value.lastUsedFilename {
            open(last, automaticVaultSwitch: fromVaultSwitch)
            return
        }
        // Nothing remembered: take whatever the vault has, most recent first.
        vault.rows(query: "", state: state.value, current: nil, order: settings.value.noteOrder) {
            [weak self] snapshot in
            guard let self else { return }
            if fromVaultSwitch {
                guard self.canCompleteAutomaticOpen(originGeneration: originGeneration) else { return }
            }
            if let first = snapshot.rows.first {
                self.open(first.filename, automaticVaultSwitch: fromVaultSwitch)
            } else {
                self.pendingVaultSwitchOpen = false
                if !fromVaultSwitch || !self.isDraft {
                    self.createNote(title: "")
                }
            }
        }
    }

    private func adoptAutomaticReopen(
        filename: String,
        text: String,
        hash: String,
        recordingHistory: Bool,
        originGeneration: Int,
        session: VaultSession
    ) {
        // Pause key routing and flush any already-posted `.edited` messages from the blank draft
        // before adopting so an in-transit keystroke cannot land on the reopened note (222).
        prepareForVaultSwitch { [weak self] acknowledged in
            guard let self, self.vault.isCurrent(session) else { return }
            guard acknowledged, self.canCompleteAutomaticOpen(originGeneration: originGeneration) else {
                self.restoreFocusIfVisible()
                return
            }
            self.pendingVaultSwitchOpen = false
            self.adopt(filename: filename, text: text, hash: hash, recordingHistory: recordingHistory)
        }
    }

    private func clearAutomaticDownloadBannerIfShowing(matching token: UUID? = nil) {
        if let token {
            guard automaticDownloadBannerToken == token else { return }
        } else {
            guard automaticDownloadBannerToken != nil else { return }
        }
        automaticDownloadBannerToken = nil
        hideBanner()
    }

    /// `recordingHistory` is false only when ⌘[ / ⌘] are the ones doing the opening — walking the
    /// history must not itself write history, or Back would just alternate between two notes forever.
    func open(_ filename: String, recordingHistory: Bool = true, automaticVaultSwitch: Bool = false) {
        if !automaticVaultSwitch { pendingVaultSwitchOpen = false }
        let originGeneration = draftGeneration
        let session = vault.currentSession
        guard filename != currentFilename else {
            restoreFocusIfVisible()
            return
        }
        flush(trigger: .noteSwitched)

        vault.load(filename) { [weak self] result in
            guard let self else { return }
            if automaticVaultSwitch {
                guard self.canCompleteAutomaticOpen(originGeneration: originGeneration) else { return }
            }
            switch result {
            case .loaded(let text, let hash):
                if automaticVaultSwitch {
                    self.adoptAutomaticReopen(
                        filename: filename,
                        text: text,
                        hash: hash,
                        recordingHistory: recordingHistory,
                        originGeneration: originGeneration,
                        session: session
                    )
                } else {
                    self.pendingVaultSwitchOpen = false
                    self.adopt(
                        filename: filename, text: text, hash: hash, recordingHistory: recordingHistory)
                }

            case .downloading:
                // Decision 13: never read an evicted note on the main thread, and never pretend a
                // download is instant — it is 5–20 s even for a tiny file.
                let bannerToken = automaticVaultSwitch ? UUID() : nil
                self.showBanner(.downloading)
                self.automaticDownloadBannerToken = bannerToken
                self.vault.download(filename) { [weak self] downloaded in
                    guard let self else { return }
                    if automaticVaultSwitch {
                        if let bannerToken {
                            self.clearAutomaticDownloadBannerIfShowing(matching: bannerToken)
                        }
                        guard self.canCompleteAutomaticOpen(originGeneration: originGeneration) else { return }
                        if case .loaded(let text, let hash) = downloaded {
                            self.adoptAutomaticReopen(
                                filename: filename,
                                text: text,
                                hash: hash,
                                recordingHistory: recordingHistory,
                                originGeneration: originGeneration,
                                session: session
                            )
                        } else {
                            self.pendingVaultSwitchOpen = false
                            self.showBanner(.problem("Could not download \(filename) from iCloud."))
                        }
                        return
                    }
                    self.pendingVaultSwitchOpen = false
                    if case .loaded(let text, let hash) = downloaded {
                        self.adopt(
                            filename: filename, text: text, hash: hash,
                            recordingHistory: recordingHistory)
                    } else {
                        self.showBanner(.problem("Could not download \(filename) from iCloud."))
                    }
                }

            case .missing:
                self.state.update { $0.notes.removeValue(forKey: filename) }
                self.checkVaultStillThere()

                // And then open something, because a pane bound to *no* note silently throws away
                // everything typed into it: `flush` returns at its first guard when there is no
                // filename, so the buffer fills up, the word count rises, and not one byte is ever
                // written. Reachable any time the last-used note is gone — deleted in the Finder
                // while Pane was closed, or the vault re-pointed at a folder that does not have it.
                //
                // This terminates: the line above drops the missing note from `notes`, so the next
                // pass picks a different one, and an empty vault ends at a draft rather than
                // another lookup.
                if self.currentFilename == nil, (!self.isDraft || self.pendingVaultSwitchOpen) {
                    self.openLastUsedNote(fromVaultSwitch: automaticVaultSwitch)
                }

            case .failed(let message):
                self.pendingVaultSwitchOpen = false
                self.showBanner(.problem("Could not open \(filename): \(message)"))
            }
        }
    }

    private func adopt(
        filename: String, text: String, hash: String, recordingHistory: Bool = true
    ) {
        // Everything typed since `open` asked for this note belongs to the note that was on screen
        // while it was being fetched, and the next four lines replace the buffer holding it.
        //
        // `open` flushes too, which covers the ordinary case where a note loads in a millisecond.
        // A note that has to be **downloaded** does not: decision 13 measures that at 5–20 seconds,
        // and the pane goes on showing and accepting edits into the previous note for all of it
        // (decision 8 — the panel is never made read-only). Measured on the running app: type a
        // character while "Downloading from iCloud…" is up, let the download land inside the 500 ms
        // debounce, and the character is gone — the write timer fires after the buffer has already
        // been replaced, finds the new note's text against the new note's baseline, and declines.
        //
        // That is decision 10's write model wrong for the **fifth** time and silent for the fifth
        // time, and the shape is decisions 56 and 74's exactly: something replacing or moving the
        // buffer without putting what was in it somewhere first.
        if filename != currentFilename { flush(trigger: .noteSwitched) }

        // Recorded here rather than in `open` so the history can only ever contain notes that really
        // opened — a filename that turned out to be missing never reaches this line, which is what
        // keeps Back from walking onto a note that has since been deleted.
        if recordingHistory { recordVisit(filename) }
        // Opening a real note ends any draft. The draft's own text, if it had any, was written by
        // the `flush(trigger: .noteSwitched)` every caller of `open` runs first.
        draftGeneration &+= 1
        deleteCreatedDraftGeneration = nil
        isDraft = false
        currentFilename = filename

        let failedDelete = failedPendingDeletes.first { $0.filename == filename }
        failedPendingDeletes.removeAll { $0.filename == filename }
        let failedRecovery = failedRecoveries.first { $0.sourceFilename == filename }
        failedRecoveries.removeAll { $0.sourceFilename == filename }
        let pendingQueued = queuedWrites.first { $0.filename == filename }
            ?? (inFlightWrite?.filename == filename ? inFlightWrite : nil)
        let reconciled: (text: String, baselineHash: String, needsFlush: Bool)
        if let pendingQueued, pendingQueued.hash != hash {
            reconciled = (
                text: pendingQueued.text,
                baselineHash: pendingQueued.diskHash ?? hash,
                needsFlush: false
            )
        } else {
            let retainedSnapshot = failedDelete
                ?? failedRecovery.map {
                    VaultSync.PendingDelete(filename: filename, text: $0.text, diskHash: $0.expectedHash)
                }
            reconciled = VaultSync.reconcileReopenedNote(
                diskText: text, diskHash: hash, failedPendingDelete: retainedSnapshot
            )
        }
        bufferText = reconciled.text
        baselineHash = reconciled.baselineHash
        // Arriving at a note settles its name unless this pane just made it. "The note has not been
        // left" is the rule, and a note switch is leaving it (decision 103).
        unsettledName = (filename == pendingCreatedName) ? filename : nil
        pendingCreatedName = nil

        state.update { $0.recordOpen(filename, at: Date()) }
        var pane = paneState
        pane.noteFilename = filename
        paneState = pane

        let noteState = state.value.note(filename)
        editor.call(
            "loadNote",
            [filename, reconciled.text, min(noteState.caretOffset, reconciled.text.utf16.count), noteState.isPinned]
        )
        hideBanner()
        restoreFocusIfVisible()
        if reconciled.needsFlush { scheduleWrite() }

        // Decision 105b, on load as well as on a vault change: a losing version can have been filed
        // days ago, while this note was not open, and nothing would ever have surfaced it. After
        // `hideBanner`, because finding one raises the banner.
        harvestConflicts(of: filename)
        refreshSwitcherIfOpen()
    }

    /// ⌘N, and the switcher's "no results — ⏎ makes one titled with what you typed".
    ///
    /// With a title the note is real immediately: the user has already said what it is called, so
    /// there is nothing to wait for. Without one — which is every ⌘N — the pane takes a draft and
    /// the file appears at the first write. See `isDraft`.
    func createNote(title: String) {
        flush(trigger: .noteSwitched)
        guard title.isEmpty else {
            createNote(text: title + "\n")
            return
        }
        beginDraft()
    }

    /// An empty pane pointing at nothing, ready to be typed into.
    private func beginDraft() {
        draftGeneration &+= 1
        deleteCreatedDraftGeneration = nil
        pendingVaultSwitchOpen = false
        currentFilename = nil
        bufferText = ""
        baselineHash = nil
        isDraft = true

        var pane = paneState
        pane.noteFilename = nil
        paneState = pane

        // Empty filename rather than a made-up one: the web layer reads it as "no note", so ⌃X and
        // the pin decline rather than acting on a file that does not exist.
        editor.call("loadNote", ["", "", 0, false])
        hideBanner()
        restoreFocusIfVisible()
        refreshSwitcherIfOpen()
    }

    /// Creates a note that already has its text — a duplicate, or a switcher query.
    private func createNote(text: String) {
        vault.create(text: text) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let created):
                if self.isDraining {
                    self.state.update { $0.recordOpen(created.filename, at: Date()) }
                    return
                }
                self.currentFilename = nil        // force `open` past its no-op guard
                // A note made from a switcher query is named from the query, and the user carries on
                // typing the first line — so its name is as unsettled as a draft's (decision 103).
                self.pendingCreatedName = created.filename
                self.open(created.filename)
            case .failure(let error):
                if self.isDraining { self.writeFailedDuringDrain = true }
                self.showBanner(.problem("Could not create a note: \(error.localizedDescription)"))
                self.checkVaultStillThere()
            }
        }
    }

    /// Turns a draft into a real note, naming it from what has been typed.
    ///
    /// An empty draft is deliberately not written: a note you asked for and did not write in should
    /// leave nothing behind rather than a zero-length file whose name is frozen forever. Whitespace
    /// counts as empty for the same reason — a stray Return is not a note.
    private func materialiseDraft() {
        let text = bufferText
        let generation = draftGeneration
        // If this draft's create is already in flight, always record the latest buffer — even if
        // cleared — so departing via ⌘N never leaves erased text behind or recovers stale bytes (222).
        if materialisingDrafts[generation] != nil {
            materialisingDrafts[generation] = text
            return
        }
        guard Self.hasNonWhitespace(text) else { return }
        materialisingDrafts[generation] = text

        vault.create(text: text) { [weak self] result in
            guard let self else { return }
            let latestText = self.materialisingDrafts.removeValue(forKey: generation) ?? text
            switch result {
            case .success(let created):
                if self.isDraft, self.draftGeneration == generation {
                    self.isDraft = false
                    self.adoptDraft(filename: created.filename, hash: created.hash)
                    return
                }
                // User already departed this draft (e.g. ⌘N or note switch). If newer text arrived
                // before departure, flush those tail edits to the newly created file too (222).
                let latestHash = ContentHash.of(MarkdownDocument.normalizeTrailingNewline(latestText))
                if latestHash != created.hash {
                    let writeID = UUID()
                    self.detachedWrites[writeID] = latestText
                    self.vault.write(
                        text: latestText, to: created.filename, expectedHash: created.hash
                    ) { [weak self] writeResult in
                        guard let self else { return }
                        self.detachedWrites.removeValue(forKey: writeID)
                        if case .failed(let message) = writeResult {
                            self.retainFailedRecovery(
                                filename: created.filename, expectedHash: created.hash, text: latestText
                            )
                            if self.isDraining { self.writeFailedDuringDrain = true }
                            self.showBanner(.problem("Could not save: \(message)"))
                            self.checkVaultStillThere()
                        }
                    }
                }
            case .failure(let error):
                if self.isDraining { self.writeFailedDuringDrain = true }
                // If the user switched to another note or ⌘N draft while this create was pending,
                // keep the latest non-empty text in `failedRecoveries` so nothing is lost (222).
                if self.draftGeneration != generation {
                    self.retainFailedRecovery(filename: nil, expectedHash: nil, text: latestText)
                }
                self.showBanner(.problem("Could not create a note: \(error.localizedDescription)"))
                self.checkVaultStillThere()
            }
        }
    }

    /// Points the pane at the file a draft just became, **without reloading it**.
    ///
    /// Deliberately not `adopt`: the buffer is already on screen and the user is typing in it, so
    /// sending `loadNote` would replace the document under their hands and move the caret. All that
    /// changes here is which file the buffer belongs to.
    private func adoptDraft(filename: String, hash: String) {
        recordVisit(filename)
        currentFilename = filename
        baselineHash = hash
        // Decision 103. This is the exact case the decision exists for: the file has just appeared
        // under whatever the first line said at the 500 ms pause, which is very often half a title.
        unsettledName = filename

        state.update {
            $0.recordOpen(filename, at: Date())
            // Seeded from the caret the editor last reported, because a draft has no filename to
            // record one under: `.edited` keys `recordCaret` on `currentFilename`, which is nil for
            // the whole of a draft's life. Without this the entry starts at 0, and a reload arriving
            // before the next keystroke — an external write, an eviction — puts the caret at the top
            // of the note. What is typed next then goes into the **title**, which decision 103 uses
            // to rename the file.
            $0.recordCaret(filename, offset: lastReportedCaret)
        }
        var pane = paneState
        pane.noteFilename = filename
        paneState = pane

        editor.call("setNoteFilename", [filename])
        onPinsChanged?()
        refreshSwitcherIfOpen()

        // Typing carried on while the create was in flight, so what is on disk is already behind.
        if bufferHash != baselineHash { scheduleWrite() }
    }

    /// ⌘D. Raycast's key, carried across for the reason decision 39 gives.
    ///
    /// The buffer comes from the web layer rather than being re-read from disk, so a duplicate taken
    /// mid-sentence contains the sentence — the same argument Copy as Markdown makes against the
    /// 500 ms write debounce. The original is flushed first so both copies exist in full.
    private func duplicate(text: String) {
        flush(trigger: .noteSwitched)
        vault.create(text: text) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let created):
                if self.isDraining {
                    self.state.update { $0.recordOpen(created.filename, at: Date()) }
                    return
                }
                self.currentFilename = nil        // force `open` past its no-op guard
                // A copy is named after the note it came from, and retitling the copy is most of
                // why anyone makes one — so its name follows too, until the copy is left
                // (decision 103). Without this a duplicate keeps the original's slug for life.
                self.pendingCreatedName = created.filename
                self.open(created.filename)
                // Decision 50's rule, which had only ever been applied to ⌃X: an action with a
                // consequence that says nothing reads as "nothing happened". ⌘D is the worst case
                // for it — the copy opens looking exactly like the note you were just in, so
                // without this the only evidence anything happened is a filename you cannot see.
                //
                // One word, because that is the whole of what needs saying (decision 76).
                self.editor.call("showToast", ["Duplicated"])
            case .failure(let error):
                self.showBanner(.problem("Could not duplicate the note: \(error.localizedDescription)"))
                self.checkVaultStillThere()
            }
        }
    }

    func togglePin(_ filename: String?) {
        guard let filename = filename ?? currentFilename else { return }
        var pinned = false
        state.update { pinned = $0.togglePin(filename) }

        if filename == currentFilename {
            editor.call("setPinned", [pinned])
        }
        onPinsChanged?()
        refreshSwitcherIfOpen()
    }

    private func delete(_ filename: String) {
        guard !deletingFilenames.contains(filename) else { return }
        if pendingManualRename?.filename == filename { pendingManualRename = nil }
        if activeRenameDialogFilename == filename { activeRenameDialogFilename = nil }

        if filename == currentFilename {
            // Flush latest edits before moving the file to Recently Deleted (56).
            // Capture the exact buffer bytes and known disk hash now so neither ⌘N nor an undo
            // back to the pre-write baseline during a held write can archive stale text (222).
            writeTimer?.cancel()
            writeTimer = nil
            deletingFilenames.insert(filename)
            queuedWrites.removeAll { $0.filename == filename }
            failedPendingDeletes.removeAll { $0.filename == filename }
            failedRecoveries.removeAll { $0.sourceFilename == filename }
            if isWriting {
                pendingDeletes.append(
                    VaultSync.PendingDelete(filename: filename, text: bufferText, diskHash: baselineHash)
                )
                return
            }
            if bufferHash != baselineHash {
                let pending = VaultSync.PendingDelete(
                    filename: filename, text: bufferText, diskHash: baselineHash
                )
                pendingDeletes.append(pending)
                writeForPendingDelete(pending)
                return
            }
        } else {
            deletingFilenames.insert(filename)
            // If this non-current note still has an in-flight or queued write (e.g. typed V2,
            // pressed ⌘N, then deleted it from ⌘P), route its latest snapshot through the same
            // save-before-delete gate so Recently Deleted receives V2 instead of V1 (56, 222).
            let queuedSnapshot: QueuedWrite? = {
                if let index = queuedWrites.firstIndex(where: { $0.filename == filename }) {
                    return queuedWrites.remove(at: index)
                }
                if let inFlight = inFlightWrite, inFlight.filename == filename {
                    return inFlight
                }
                return nil
            }()
            let failedSnapshot: VaultSync.PendingDelete? = {
                if let index = failedPendingDeletes.firstIndex(where: { $0.filename == filename }) {
                    return failedPendingDeletes.remove(at: index)
                }
                if let index = failedRecoveries.firstIndex(where: { $0.sourceFilename == filename }) {
                    let recovery = failedRecoveries.remove(at: index)
                    return VaultSync.PendingDelete(
                        filename: filename, text: recovery.text, diskHash: recovery.expectedHash
                    )
                }
                return nil
            }()
            failedRecoveries.removeAll { $0.sourceFilename == filename }

            if let snapshot = queuedSnapshot {
                let pending = VaultSync.PendingDelete(
                    filename: filename, text: snapshot.text, diskHash: snapshot.diskHash
                )
                pendingDeletes.append(pending)
                if !isWriting { writeForPendingDelete(pending) }
                return
            }
            if let pending = failedSnapshot {
                pendingDeletes.append(pending)
                if !isWriting { writeForPendingDelete(pending) }
                return
            }
        }

        enqueueDelete(filename)
    }

    private func enqueueDelete(_ filename: String) {
        vault.delete(filename) { [weak self] ok in
            guard let self else { return }
            self.deletingFilenames.remove(filename)
            let postEdit = self.postDeleteEdits.removeValue(forKey: filename)
            guard ok else {
                // Delete failed: preserve any edits typed while the delete was pending, whether
                // the note is still open or the user already moved on via ⌘N (222).
                if filename == self.currentFilename {
                    if self.bufferHash != self.baselineHash { self.scheduleWrite() }
                } else if let postEdit {
                    self.retainFailedRecovery(
                        filename: filename, expectedHash: postEdit.expectedHash, text: postEdit.text
                    )
                }
                return
            }
            self.state.update { $0.notes.removeValue(forKey: filename) }
            self.onPinsChanged?()

            self.editor.call("showToast", ["Moved to Recently Deleted"])

            if filename == self.currentFilename {
                self.currentFilename = nil
                self.baselineHash = nil
                self.bufferText = ""
                // Always bind a real blank draft before reopening so typing during an async load
                // (or after a rejected drain) is preserved and cancels the automatic open (222).
                self.draftGeneration &+= 1
                self.isDraft = true
                self.editor.call("loadNote", ["", "", 0, false])
                if self.isDraining {
                    self.deleteCreatedDraftGeneration = self.draftGeneration
                } else {
                    self.openLastUsedNote(fromVaultSwitch: true)
                }
            }
            if !self.isDraining { self.refreshSwitcherIfOpen() }
        }
    }

    // MARK: - Writing

    /// Decision 10: 500 ms after typing stops, and immediately on dismiss, blur, quit and note
    /// switch.
    private func scheduleWrite() {
        writeTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.flush(trigger: .typingStopped) }
        }
        writeTimer = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + WritePolicy.delay(for: .typingStopped),
            execute: work
        )
    }

    func flush(trigger: WritePolicy.Trigger) {
        writeTimer?.cancel()
        writeTimer = nil

        // A draft has no file to write to yet, so the write *is* the creation (see `isDraft`).
        // Every trigger reaches here — typing stopped, dismiss, blur, quit, note switch — which is
        // what makes "the file appears at the first write" true rather than aspirational.
        if isDraft {
            materialiseDraft()
            return
        }

        guard let filename = currentFilename, !deletingFilenames.contains(filename) else { return }

        // One write in flight at a time. Check `isWriting` *before* comparing against `baselineHash`:
        // while a write is in flight, `baselineHash` still holds the pre-write hash, so an undo
        // back to that baseline (⌘Z) matches `baselineHash` now and diverges as soon as the write
        // returns; capturing filename + text + hash also preserves V2 if the user departs via ⌘N (222).
        guard !isWriting else {
            let queued = QueuedWrite(
                filename: filename, text: bufferText, hash: bufferHash, diskHash: baselineHash
            )
            if let existing = queuedWrites.firstIndex(where: { $0.filename == filename }) {
                queuedWrites[existing] = queued
            } else {
                queuedWrites.append(queued)
            }
            return
        }
        guard bufferHash != baselineHash else { return }
        startWrite(filename: filename, text: bufferText, expectedHash: baselineHash, trigger: trigger)
    }

    private func startWrite(
        filename: String,
        text: String,
        expectedHash: String?,
        trigger: WritePolicy.Trigger
    ) {
        let normalizedHash = ContentHash.of(MarkdownDocument.normalizeTrailingNewline(text))
        inFlightWrite = QueuedWrite(
            filename: filename, text: text, hash: normalizedHash, diskHash: expectedHash
        )
        vault.write(text: text, to: filename, expectedHash: expectedHash) { [weak self] result in
            guard let self else { return }
            self.inFlightWrite = nil
            var didWrite = false
            let outcome: VaultSync.PendingDelete.WriteOutcome

            switch result {
            case .written(let hash):
                if filename == self.currentFilename { self.baselineHash = hash }
                if let post = self.postDeleteEdits[filename] {
                    self.postDeleteEdits[filename] = (text: post.text, expectedHash: hash)
                }
                didWrite = true
                outcome = .written(hash: hash)

            case .conflicted(let sibling, let hash):
                if self.pendingManualRename?.filename == filename { self.pendingManualRename = nil }
                if filename == self.currentFilename {
                    self.adoptConflictSibling(from: filename, to: sibling, hash: hash)
                }
                if self.deletingFilenames.contains(filename) {
                    self.deletingFilenames.remove(filename)
                    self.deletingFilenames.insert(sibling)
                }
                if let post = self.postDeleteEdits.removeValue(forKey: filename) {
                    self.postDeleteEdits[sibling] = (text: post.text, expectedHash: hash)
                }
                outcome = .conflicted(sibling: sibling, hash: hash)

            case .failed(let message):
                if self.pendingManualRename?.filename == filename { self.pendingManualRename = nil }
                if self.isDraining { self.writeFailedDuringDrain = true }
                // Only retain this failed snapshot if neither `queuedWrites` nor `pendingDeletes`
                // already holds a newer snapshot (including an intentional clear) for this note (222).
                let hasNewerQueued = self.queuedWrites.contains { $0.filename == filename }
                let hasPendingDelete = self.pendingDeletes.contains { $0.filename == filename }
                if filename != self.currentFilename, !hasNewerQueued, !hasPendingDelete {
                    self.retainFailedRecovery(filename: filename, expectedHash: expectedHash, text: text)
                }
                self.showBanner(.problem("Could not save: \(message)"))
                self.checkVaultStillThere()
                outcome = .failed
            }

            let hadPendingDelete = self.pendingDeletes.contains { $0.filename == filename }
            self.drainDeferredWorkAfterWriteGate(for: filename, outcome: outcome, trigger: trigger)
            if !self.isWriting, didWrite, !hadPendingDelete {
                // Decision 103, and deliberately here rather than in the `.written` case above: the
                // bytes have to be on disk under the old name before anything moves, **and** no
                // further write may be pending. A write requested during this one is enqueued for
                // the *old* filename, and the write lane is serial — so renaming first would put
                // that write behind the move, where `VaultIO.write`'s `case .missing: break`
                // recreates the old name. That is the very duplicate this decision came to fix,
                // arriving by a different door.
                self.considerRename()
            }
        }
    }

    private func adoptConflictSibling(from filename: String, to sibling: String, hash: String) {
        if activeRenameDialogFilename == filename { activeRenameDialogFilename = nil }
        // Decision 8. The original keeps the other machine's version; our text is now in the
        // sibling, so the pane follows its own words there rather than sitting on a file it
        // is no longer allowed to write. Nothing is lost and nothing goes read-only.
        currentFilename = sibling
        baselineHash = hash
        state.update { s in
            var moved = s.note(filename)
            moved.lastOpened = Date()
            s.notes[sibling] = moved
        }
        var pane = paneState
        pane.noteFilename = sibling
        paneState = pane

        // Tell the web layer so ⌃X / ⇧⌘P target the sibling instead of the original.
        editor.call("setNoteFilename", [sibling])
        showBanner(.conflict)
    }

    private func writeForPendingDelete(_ pending: VaultSync.PendingDelete) {
        let filename = pending.filename
        inFlightWrite = QueuedWrite(
            filename: filename, text: pending.text, hash: pending.hash, diskHash: pending.diskHash
        )
        vault.write(text: pending.text, to: filename, expectedHash: pending.diskHash) { [weak self] result in
            guard let self else { return }
            self.inFlightWrite = nil

            let outcome: VaultSync.PendingDelete.WriteOutcome
            switch result {
            case .written(let hash):
                if filename == self.currentFilename { self.baselineHash = hash }
                if let post = self.postDeleteEdits[filename] {
                    self.postDeleteEdits[filename] = (text: post.text, expectedHash: hash)
                }
                outcome = .written(hash: hash)

            case .conflicted(let sibling, let hash):
                self.deletingFilenames.remove(filename)
                self.deletingFilenames.insert(sibling)
                if let post = self.postDeleteEdits.removeValue(forKey: filename) {
                    self.postDeleteEdits[sibling] = (text: post.text, expectedHash: hash)
                }
                if filename == self.currentFilename {
                    self.adoptConflictSibling(from: filename, to: sibling, hash: hash)
                }
                outcome = .conflicted(sibling: sibling, hash: hash)

            case .failed(let message):
                if self.isDraining { self.writeFailedDuringDrain = true }
                self.showBanner(.problem("Could not save: \(message)"))
                self.checkVaultStillThere()
                outcome = .failed
            }

            self.drainDeferredWorkAfterWriteGate(for: filename, outcome: outcome, trigger: .noteSwitched)
        }
    }

    private func drainDeferredWorkAfterWriteGate(
        for finishedFilename: String?,
        outcome: VaultSync.PendingDelete.WriteOutcome?,
        trigger: WritePolicy.Trigger
    ) {
        if let finishedFilename,
           let qIndex = queuedWrites.firstIndex(where: { $0.filename == finishedFilename }) {
            switch outcome {
            case .written(let hash):
                queuedWrites[qIndex].diskHash = hash
                if queuedWrites[qIndex].hash == hash {
                    queuedWrites.remove(at: qIndex)
                }
            case .conflicted(let sibling, let hash):
                queuedWrites[qIndex].filename = sibling
                queuedWrites[qIndex].diskHash = hash
                if queuedWrites[qIndex].hash == hash {
                    queuedWrites.remove(at: qIndex)
                }
            case .failed:
                let dropped = queuedWrites.remove(at: qIndex)
                if dropped.filename != currentFilename {
                    // Replaces any older snapshot for this note; an intentional clear drops it.
                    retainFailedRecovery(
                        filename: dropped.filename, expectedHash: dropped.diskHash, text: dropped.text
                    )
                }
            case nil:
                break
            }
        }

        if let finishedFilename,
           let index = pendingDeletes.firstIndex(where: { $0.filename == finishedFilename }) {
            let action = pendingDeletes[index].nextAction(afterWrite: outcome)
            switch action {
            case .deleteNow(let target):
                pendingDeletes.remove(at: index)
                enqueueDelete(target)
            case .writeBeforeDelete(let target, let text, let expectedHash):
                let next = VaultSync.PendingDelete(filename: target, text: text, diskHash: expectedHash)
                pendingDeletes[index] = next
                writeForPendingDelete(next)
                return
            case .abort(let target):
                let failed = pendingDeletes.remove(at: index)
                deletingFilenames.remove(target)
                let postEdit = postDeleteEdits.removeValue(forKey: target)
                if target == currentFilename {
                    if bufferHash != baselineHash { scheduleWrite() }
                } else if let postEdit {
                    retainFailedPendingDeleteIfDetached(
                        VaultSync.PendingDelete(
                            filename: target, text: postEdit.text, diskHash: failed.diskHash
                        )
                    )
                } else {
                    retainFailedPendingDeleteIfDetached(failed)
                }
            }
        }

        while !isWriting, !pendingDeletes.isEmpty {
            let action = pendingDeletes[0].nextAction(afterWrite: nil)
            switch action {
            case .deleteNow(let target):
                pendingDeletes.removeFirst()
                enqueueDelete(target)
            case .writeBeforeDelete(let target, let text, let expectedHash):
                let next = VaultSync.PendingDelete(filename: target, text: text, diskHash: expectedHash)
                pendingDeletes[0] = next
                writeForPendingDelete(next)
                return
            case .abort(let target):
                let failed = pendingDeletes.removeFirst()
                deletingFilenames.remove(target)
                let postEdit = postDeleteEdits.removeValue(forKey: target)
                if target == currentFilename {
                    if bufferHash != baselineHash { scheduleWrite() }
                } else if let postEdit {
                    retainFailedPendingDeleteIfDetached(
                        VaultSync.PendingDelete(
                            filename: target, text: postEdit.text, diskHash: failed.diskHash
                        )
                    )
                } else {
                    retainFailedPendingDeleteIfDetached(failed)
                }
            }
        }

        while !isWriting, !queuedWrites.isEmpty {
            let next = queuedWrites.removeFirst()
            guard !deletingFilenames.contains(next.filename) else { continue }
            guard next.hash != next.diskHash else { continue }
            startWrite(
                filename: next.filename,
                text: next.text,
                expectedHash: next.diskHash,
                trigger: trigger
            )
            return
        }

        if !isWriting, let manual = pendingManualRename {
            pendingManualRename = nil
            performManualRename(filename: manual.filename, to: manual.newName, text: manual.text)
        }
    }

    private func retainFailedRecovery(filename: String?, expectedHash: String?, text: String) {
        if let filename {
            failedRecoveries.removeAll { $0.sourceFilename == filename }
            // Keep empty/whitespace writes for existing files so clearing a note and departing
            // still retries on drain instead of leaving stale text on disk (222).
            failedRecoveries.append(
                UnsavedRecovery(sourceFilename: filename, expectedHash: expectedHash, text: text, caret: 0)
            )
            return
        }
        guard Self.hasNonWhitespace(text) else { return }
        failedRecoveries.append(
            UnsavedRecovery(sourceFilename: nil, expectedHash: nil, text: text, caret: 0)
        )
    }

    private func retainFailedPendingDeleteIfDetached(_ failed: VaultSync.PendingDelete) {
        // When the note is still open, `bufferText` already holds its latest bytes. When the pane
        // has moved on (e.g. ⌘N), keep the snapshot so neither a later drain nor missing-vault
        // recovery loses it (222).
        guard failed.filename != currentFilename else { return }
        failedPendingDeletes.removeAll { $0.filename == failed.filename }
        failedPendingDeletes.append(failed)
    }

    private var hasUnsavedChanges: Bool {
        if !pendingDeletes.isEmpty || !failedPendingDeletes.isEmpty || !failedRecoveries.isEmpty
            || !inFlightRecoveries.isEmpty || !materialisingDrafts.isEmpty
            || !detachedWrites.isEmpty || !queuedWrites.isEmpty {
            return true
        }
        if isDraft {
            return Self.hasNonWhitespace(bufferText)
        }
        guard let filename = currentFilename, !deletingFilenames.contains(filename) else {
            return false
        }
        return bufferHash != baselineHash
    }

    struct UnsavedRecovery {
        let sourceFilename: String?
        let expectedHash: String?
        let text: String
        let caret: Int

        init(sourceFilename: String? = nil, expectedHash: String? = nil, text: String, caret: Int) {
            self.sourceFilename = sourceFilename
            self.expectedHash = expectedHash
            self.text = text
            self.caret = caret
        }
    }

    /// Captures all unsaved snapshots (any failed or detached deferred deletes, failed recovery
    /// notes, and the current unsaved buffer) before a missing-vault recovery switch (222).
    func unsavedRecoverySnapshot() -> [UnsavedRecovery] {
        var snapshots: [UnsavedRecovery] = []
        for item in failedRecoveries
            where !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Strip any old-vault filename/hash so cross-vault recovery always uses exclusive create (222).
            snapshots.append(UnsavedRecovery(text: item.text, caret: item.caret))
        }
        for item in inFlightRecoveries.values
            where !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            snapshots.append(UnsavedRecovery(text: item.text, caret: item.caret))
        }
        for item in failedPendingDeletes
            where !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            snapshots.append(UnsavedRecovery(text: item.text, caret: 0))
        }
        var coveredPostDeleteFilenames: Set<String> = []
        for item in pendingDeletes where item.filename != currentFilename {
            let latestText = postDeleteEdits[item.filename]?.text ?? item.text
            coveredPostDeleteFilenames.insert(item.filename)
            if !latestText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                snapshots.append(UnsavedRecovery(text: latestText, caret: 0))
            }
        }
        for (filename, post) in postDeleteEdits
            where filename != currentFilename && !coveredPostDeleteFilenames.contains(filename)
            && !post.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            snapshots.append(UnsavedRecovery(text: post.text, caret: 0))
        }
        for (generation, text) in materialisingDrafts where generation != draftGeneration
            && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            snapshots.append(UnsavedRecovery(text: text, caret: 0))
        }
        for text in detachedWrites.values
            where !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            snapshots.append(UnsavedRecovery(text: text, caret: 0))
        }
        if let inFlight = inFlightWrite,
           inFlight.filename != currentFilename,
           !queuedWrites.contains(where: { $0.filename == inFlight.filename }),
           !pendingDeletes.contains(where: { $0.filename == inFlight.filename }),
           !inFlight.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            snapshots.append(UnsavedRecovery(text: inFlight.text, caret: 0))
        }
        for item in queuedWrites where item.filename != currentFilename
            && !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            snapshots.append(UnsavedRecovery(text: item.text, caret: 0))
        }
        let currentBufferUnsaved: Bool = {
            if isDraft { return true }
            guard let filename = currentFilename else { return false }
            if pendingDeletes.contains(where: { $0.filename == filename })
                || postDeleteEdits[filename] != nil {
                return true
            }
            return !deletingFilenames.contains(filename) && bufferHash != baselineHash
        }()
        if currentBufferUnsaved,
           !bufferText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            snapshots.append(UnsavedRecovery(text: bufferText, caret: lastReportedCaret))
        }
        return snapshots
    }

    /// Restores unsaved snapshots captured before a missing-vault recovery switch into the chosen
    /// folder as unique new notes without overwriting any existing file there (222).
    func restoreUnsavedRecovery(_ recoveries: [UnsavedRecovery]) {
        guard let primary = recoveries.last else { return }
        for extra in recoveries.dropLast() {
            let detached = UnsavedRecovery(text: extra.text, caret: extra.caret)
            let recoveryID = UUID()
            inFlightRecoveries[recoveryID] = detached
            vault.create(text: detached.text) { [weak self] result in
                guard let self else { return }
                self.inFlightRecoveries.removeValue(forKey: recoveryID)
                if case .failure(let error) = result {
                    self.failedRecoveries.append(detached)
                    if self.isDraining { self.writeFailedDuringDrain = true }
                    self.showBanner(.problem("Could not recover a note: \(error.localizedDescription)"))
                }
            }
        }
        draftGeneration &+= 1
        deleteCreatedDraftGeneration = nil
        pendingVaultSwitchOpen = false
        isDraft = true
        currentFilename = nil
        baselineHash = nil
        bufferText = primary.text
        lastReportedCaret = min(max(0, primary.caret), primary.text.utf16.count)
        editor.call("loadNote", ["", primary.text, lastReportedCaret, false])
        restoreFocusIfVisible()
        flush(trigger: .noteSwitched)
        refreshSwitcherIfOpen()
    }

    /// Stops routing new keystrokes into WebContent and waits for any already-posted `.edited`
    /// messages to reach Swift before a vault switch drains the old session (222).
    func prepareForVaultSwitch(completion: @escaping @MainActor (Bool) -> Void) {
        inputPauseCount += 1
        if panel.firstResponder != nil {
            panel.makeFirstResponder(nil)
        }
        editor.flushPendingMessages { [weak self] acknowledged in
            if let self {
                self.inputPauseCount = max(0, self.inputPauseCount - 1)
            }
            completion(acknowledged)
        }
    }

    /// Restores keyboard focus when the pane is on screen, keeping focus on an open overlay
    /// (⌘P, Recently Deleted, or ⌘K) instead of moving it into the editor underneath (222).
    func restoreFocusIfVisible() {
        guard isVisible, inputPauseCount == 0 else { return }
        if switcherIsOpen || actionsIsOpen {
            panel.makeFirstResponder(editor.webView)
        } else {
            editor.focusEditor()
        }
    }

    /// Flushes any pending edit or draft and waits for `VaultService`'s write lane to land it on
    /// disk, never waiting behind searches or index scans (62, 140, 222).
    ///
    /// Loops under one shared deadline if a write, rename, deferred delete, or draft creation was
    /// already in flight and newer typing queued behind it. Reports `.timedOut` if the write lane
    /// misses the deadline or `.failed` if unsaved edits remain after the write lane clears.
    @discardableResult
    func flushAndDrain(
        trigger: WritePolicy.Trigger, timeout: TimeInterval = 2
    ) -> VaultLifecycle.DrainOutcome {
        isDraining = true
        writeFailedDuringDrain = false
        deleteCreatedDraftGeneration = nil
        defer { isDraining = false }

        let deadline = Date().addingTimeInterval(timeout)
        // Decision 103: quitting, switching, or moving the vault freezes the note's name so
        // `considerRename` does not start an extra rename off the back of this flush.
        unsettledName = nil

        // Retry any previously failed detached deferred deletes or recovery notes once on drain.
        // Never retry a stale failed delete for the currently open note; `flush` owns its buffer.
        if let current = currentFilename {
            failedPendingDeletes.removeAll { $0.filename == current }
            failedRecoveries.removeAll { $0.sourceFilename == current }
        }
        if !failedPendingDeletes.isEmpty {
            let retries = failedPendingDeletes
            failedPendingDeletes.removeAll()
            for item in retries {
                deletingFilenames.insert(item.filename)
                pendingDeletes.append(item)
            }
            if !isWriting {
                drainDeferredWorkAfterWriteGate(for: nil, outcome: nil, trigger: trigger)
            }
        }
        if !failedRecoveries.isEmpty {
            let retries = failedRecoveries
            failedRecoveries.removeAll()
            for extra in retries {
                if let source = extra.sourceFilename {
                    // Route existing-note retries through the unified write gate so a concurrent
                    // non-current delete from ⌘P waits for the retry and follows any conflict sibling (222).
                    let hash = ContentHash.of(MarkdownDocument.normalizeTrailingNewline(extra.text))
                    let queued = QueuedWrite(
                        filename: source, text: extra.text, hash: hash, diskHash: extra.expectedHash
                    )
                    if let existing = queuedWrites.firstIndex(where: { $0.filename == source }) {
                        queuedWrites[existing] = queued
                    } else {
                        queuedWrites.append(queued)
                    }
                } else {
                    let recoveryID = UUID()
                    inFlightRecoveries[recoveryID] = extra
                    vault.create(text: extra.text) { [weak self] result in
                        guard let self else { return }
                        self.inFlightRecoveries.removeValue(forKey: recoveryID)
                        if case .failure = result {
                            self.failedRecoveries.append(extra)
                            self.writeFailedDuringDrain = true
                        }
                    }
                }
            }
            if !isWriting, !queuedWrites.isEmpty {
                drainDeferredWorkAfterWriteGate(for: nil, outcome: nil, trigger: trigger)
            }
        }

        flush(trigger: trigger)
        var outcome: VaultLifecycle.DrainOutcome = .drained
        while true {
            let hadPendingDelete = !pendingDeletes.isEmpty
            let remaining = max(0, deadline.timeIntervalSinceNow)
            guard vault.drain(timeout: remaining) else {
                outcome = .timedOut
                break
            }

            // `adoptDraft` re-arms `unsettledName` when a draft materialises during drain; keep it
            // cleared so no follow-up write can trigger an extra rename.
            unsettledName = nil

            // `drain` delivered any completed write/create/rename/delete replies on the main actor.
            // If a draft just materialised while typing continued, flush those tail edits too.
            if !isWriting, materialisingDrafts.isEmpty, writeTimer != nil {
                flush(trigger: trigger)
            }
            // If a deferred delete just enqueued onto `writeQueue`, take one more drain pass so
            // the move into Recently Deleted completes before quit or vault move returns.
            let deleteJustEnqueued = hadPendingDelete && pendingDeletes.isEmpty && !deletingFilenames.isEmpty
            if isWriting || !materialisingDrafts.isEmpty || !detachedWrites.isEmpty
                || !inFlightRecoveries.isEmpty || !queuedWrites.isEmpty || !pendingDeletes.isEmpty
                || pendingManualRename != nil || deleteJustEnqueued {
                if deadline.timeIntervalSinceNow <= 0 {
                    outcome = .timedOut
                    break
                }
                continue
            }
            outcome = (hasUnsavedChanges || writeFailedDuringDrain) ? .failed : .drained
            break
        }

        // If the current note finished deleting during a non-quit drain that was then rejected,
        // reopen a note only for that delete-created draft (never overwriting a deliberate ⌘N) (222).
        let deletedDraftGen = deleteCreatedDraftGeneration
        deleteCreatedDraftGeneration = nil
        if outcome != .drained, trigger != .quitting,
           let deletedDraftGen, draftGeneration == deletedDraftGen,
           currentFilename == nil, isDraft, bufferText.isEmpty {
            openLastUsedNote(fromVaultSwitch: true)
        }
        return outcome
    }

    /// Clears the pane's and web layer's binding to the previous vault after a vault switch (222).
    ///
    /// Leaves the blank editor as a real draft (`isDraft = true`) so typing before the new vault's
    /// first note loads is preserved rather than dropped (62, 69), and clears any open ⌘P list so
    /// stale rows from the previous vault cannot be acted on against the new folder.
    func resetForVaultSwitch() {
        draftGeneration &+= 1
        deleteCreatedDraftGeneration = nil
        writeTimer?.cancel()
        writeTimer = nil
        currentFilename = nil
        bufferText = ""
        baselineHash = nil
        inFlightWrite = nil
        isHoldingWriteGate = false
        queuedWrites.removeAll()
        pendingManualRename = nil
        activeRenameDialogFilename = nil
        isDraft = true
        materialisingDrafts.removeAll()
        detachedWrites.removeAll()
        deletingFilenames.removeAll()
        pendingDeletes.removeAll()
        failedPendingDeletes.removeAll()
        failedRecoveries.removeAll()
        inFlightRecoveries.removeAll()
        postDeleteEdits.removeAll()
        pendingVaultSwitchOpen = false
        automaticDownloadBannerToken = nil
        switcherSessionID = nil
        deletedListSessionID = nil
        editorSessionID = nil
        isDownloadingCurrent = false
        unsettledName = nil
        pendingCreatedName = nil
        pendingNews = nil
        lastReportedCaret = 0
        history.removeAll()
        historyIndex = -1
        let session = vault.currentSession
        editor.call("loadNote", ["", "", 0, false]) { [weak self] in
            guard let self, self.vault.isCurrent(session) else { return }
            self.editorSessionID = session.id
            self.restoreFocusIfVisible()
        }
        if switcherIsOpen {
            if switcherShowsDeleted {
                editor.callJSON("showDeleted", ["[]"])
                sendDeletedRows()
            } else {
                editor.callJSON("showNotes", ["[]", "0", "\"\""])
            }
        }
        hideBanner()
    }

    // MARK: - The filename follows the title (decision 103)

    /// Asks whether this note's name should move, and moves it if so.
    ///
    /// Piggybacks the 500 ms write debounce rather than running a timer of its own: the question
    /// "has the title changed" only has a new answer when the text has changed, which is exactly
    /// when a write happens.
    private func considerRename() {
        guard let filename = currentFilename, unsettledName == filename, !isWriting else { return }

        let text = bufferText
        holdingTheWriteGate { done in
            vault.renameFollowingTitle(
                filename, title: MarkdownDocument.title(of: text), text: text
            ) { [weak self] result in
                defer { done() }
                guard let self, case .renamed(let newName) = result else { return }
                self.repointPendingDelete(from: filename, to: newName)
                // The pane may have moved on while the move was on the queue.
                guard self.currentFilename == filename else { return }
                self.repoint(from: filename, to: newName)
                // Carry `unsettledName` forward only if dismiss/quit/move has not already frozen it.
                if self.unsettledName == filename { self.unsettledName = newName }
            }
        }
    }

    /// Runs a file move under the same gate a write runs under.
    ///
    /// `isWriting` is not really "a write is in flight" — it is "nothing else may write to this
    /// note's name right now", and a rename needs exactly that. Without it a `scheduleWrite` timer
    /// firing mid-move enqueues a write for the *old* filename behind the move on the serial vault
    /// queue, and `VaultIO.write` recreates a note it finds missing. Anything deferred this way is
    /// flushed once the name has settled, so nothing is dropped — only delayed by one hop.
    private func holdingTheWriteGate(_ body: (@escaping @MainActor () -> Void) -> Void) {
        isHoldingWriteGate = true
        body { [weak self] in
            guard let self else { return }
            self.isHoldingWriteGate = false
            self.drainDeferredWorkAfterWriteGate(for: nil, outcome: nil, trigger: .typingStopped)
        }
    }

    private func repointPendingDelete(from old: String, to new: String) {
        var moved = false
        for index in pendingDeletes.indices where pendingDeletes[index].filename == old {
            pendingDeletes[index].filename = new
            moved = true
        }
        for index in queuedWrites.indices where queuedWrites[index].filename == old {
            queuedWrites[index].filename = new
        }
        if pendingManualRename?.filename == old {
            pendingManualRename?.filename = new
        }
        if activeRenameDialogFilename == old {
            activeRenameDialogFilename = new
        }
        for index in failedPendingDeletes.indices where failedPendingDeletes[index].filename == old {
            failedPendingDeletes[index].filename = new
        }
        for index in failedRecoveries.indices where failedRecoveries[index].sourceFilename == old {
            let item = failedRecoveries[index]
            failedRecoveries[index] = UnsavedRecovery(
                sourceFilename: new, expectedHash: item.expectedHash, text: item.text, caret: item.caret
            )
        }
        if let post = postDeleteEdits.removeValue(forKey: old) {
            postDeleteEdits[new] = post
        }
        if moved {
            deletingFilenames.remove(old)
            deletingFilenames.insert(new)
        }
    }

    /// Points everything that knows this note by name at its new one.
    ///
    /// **This is decision 74's list**, and it has now been got wrong twice — Move Notes wrote to the
    /// old folder, and after a conflict the editor did not know which file it was in, so ⌃X would
    /// have deleted the original. One function so there is one list: the pane's own pointer, the
    /// state entry carrying the caret, the pin and `lastOpened`, the pane record, the visit history,
    /// the web layer's copy of the name, the menu bar's pins, and an open switcher.
    ///
    /// `baselineHash` is deliberately untouched: a rename moves the same bytes, so what is on disk
    /// still matches what we last wrote. `NoteIndex` moves inside `VaultService.rename`, on the
    /// queue that owns it.
    private func repoint(from old: String, to new: String) {
        currentFilename = new

        state.update { s in
            if let moved = s.notes.removeValue(forKey: old) { s.notes[new] = moved }
        }

        var pane = paneState
        pane.noteFilename = new
        paneState = pane

        // Back and Forward hold filenames, so an un-rewritten entry is a ⌘[ onto a file that no
        // longer exists — which `open` would then treat as a missing note and drop from state.
        for index in history.indices where history[index] == old { history[index] = new }
        repointPendingDelete(from: old, to: new)

        // The web layer is told for the same reason the conflict path tells it: `loadNote` is the
        // only other thing that sets this, and this path must not reload (it would move the caret).
        editor.call("setNoteFilename", [new])
        onPinsChanged?()
        refreshSwitcherIfOpen()
    }

    /// ⌘K's "Rename File…" — the escape hatch for a title improved an hour later.
    ///
    /// Only the slug is editable. The timestamp is the creation time and decision 2's real content,
    /// so it is shown and not offered; a rename that could rewrite it would be a different feature.
    private func renameFileByHand() {
        guard let initialFilename = currentFilename else { return }
        let session = vault.currentSession

        let stem = (initialFilename as NSString).deletingPathExtension
        let chars = Array(stem)
        let hasTimestamp = NoteFilename.creationDate(from: initialFilename) != nil
        let prefix = hasTimestamp ? String(chars.prefix(NoteFilename.timestampWidth + 1)) : ""
        let editable = String(stem.dropFirst(prefix.count))

        // A dialog you have to type into has to be reachable, and Pane never activates on its own —
        // so this joins Settings and the vault chooser as a place where it does. `steppingAside` is
        // decision 91: the pane floats above everything, including this, until it is told not to.
        NSApp.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.messageText = "Rename File"
        // The frozen half, shown so it is clear what is not on offer.
        alert.informativeText = hasTimestamp
            ? "\(prefix)…\u{2009}.\(NoteFilename.fileExtension)"
            : initialFilename
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 22))
        field.stringValue = editable
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        activeRenameDialogFilename = initialFilename
        defer { activeRenameDialogFilename = nil }
        guard PanePanel.steppingAside({ alert.runModal() }) == .alertFirstButtonReturn else { return }

        // Resolve the note after `runModal()`: an automatic or external rename updates
        // `activeRenameDialogFilename`, while a vault switch, delete, or conflict cancels it (222).
        guard vault.isCurrent(session),
              let filename = activeRenameDialogFilename,
              currentFilename == filename,
              !deletingFilenames.contains(filename)
        else { return }

        let typed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        // An empty field is a slip, not a request for a note called `untitled` — and unlike the
        // automatic rename this one cannot be undone by typing the next character.
        guard !typed.isEmpty else { return }
        // Through `slug` rather than taken literally: what the user types is a title, and the same
        // rules that make a filename out of a first line make one out of this.
        let resolvedStem = (filename as NSString).deletingPathExtension
        let resolvedHasTimestamp = NoteFilename.creationDate(from: filename) != nil
        let resolvedPrefix = resolvedHasTimestamp
            ? String(Array(resolvedStem).prefix(NoteFilename.timestampWidth + 1))
            : ""
        let slug = NoteFilename.slug(from: typed)
        let newName = NoteFilename.unique(
            stem: resolvedPrefix + slug,
            existing: [] // uniquing against the vault happens in `VaultService.rename`, which refuses
                         // an existing destination — asking twice would race the answer anyway.
        )
        guard newName != filename else { return }

        // Decision 56: flush before the file moves. If a write is already in flight (possibly with
        // newer typing queued behind it), defer the rename until pending writes finish so a queued
        // edit never lands against the old filename after the rename (103, 222).
        flush(trigger: .noteSwitched)
        let text = bufferText
        if isWriting {
            pendingManualRename = (filename: filename, newName: newName, text: text)
            return
        }
        performManualRename(filename: filename, to: newName, text: text)
    }

    private func performManualRename(filename: String, to newName: String, text: String) {
        holdingTheWriteGate { done in
            vault.rename(filename, to: newName, text: text) { [weak self] result in
                defer { done() }
                guard let self else { return }
                switch result {
                case .renamed(let moved):
                    self.repointPendingDelete(from: filename, to: moved)
                    guard self.currentFilename == filename else { return }
                    self.repoint(from: filename, to: moved)
                    // The user has chosen a name. Nothing may move it again.
                    self.unsettledName = nil
                case .declined:
                    self.showBanner(.problem("A note is already called that."))
                case .failed(let message):
                    self.showBanner(.problem("Could not rename: \(message)"))
                }
            }
        }
    }

    // MARK: - External changes

    /// Reacts to the vault changing underneath us. Called on the main thread by the watcher.
    func vaultChanged(filenames: [String]) {
        refreshSwitcherIfOpen()

        guard let current = currentFilename else { return }
        guard filenames.contains(current) else {
            // The burst does not name the open note, so nothing here is about it — unless the note
            // is gone from the vault entirely, which is what a rename in Finder looks like from
            // here. Decision 103's external-rename half.
            followExternalRename(of: current, within: filenames) {}
            return
        }

        vault.diskState(current) { [weak self] disk in
            guard let self, current == self.currentFilename else { return }

            let diskHash: String
            switch disk {
            case .unreadable:
                return

            case .missing:
                // A rename usually names *both* paths in one burst, so this is where following one
                // most often starts — the old name is in `filenames` and gone from disk.
                self.followExternalRename(of: current, within: filenames) { [weak self] in
                    guard let self else { return }
                    // Genuinely gone, and not a rename. Either the whole vault went — which is
                    // decision 13's "choose vault", not this — or another machine deleted the note
                    // this pane has open.
                    if self.vaultIsMissing() {
                        self.onVaultMissing?()
                        return
                    }
                    self.noteDeletedElsewhere(current)
                }
                return

            case .evicted:
                // Decision 105a. The open note has been dataless-ed under us — "Optimize Mac Storage"
                // reclaiming it, or a remote update arriving as a placeholder. Before this the pane
                // showed stale text with no banner: "downloading…" only ever fired on `open`.
                self.reloadEvictedNote(current)
                return

            case .available(let hash):
                diskHash = hash
            }

            // Decision 105b. iCloud files a losing version rather than telling anyone, and it can
            // arrive long after the edit that caused it — which is why this is here as well as on
            // load, and why Pane's own hash conflict does not cover it.
            self.harvestConflicts(of: current)

            switch VaultSync.react(
                diskHash: diskHash,
                baselineHash: self.baselineHash,
                bufferHash: self.bufferHash
            ) {
            case .ignoreEcho, .noChange:
                break

            case .adoptBaseline:
                self.baselineHash = diskHash
                // Somebody else's write, byte-identical to our buffer but not to our baseline. It is
                // still somebody else: decision 103 freezes the name (another tool knows this file
                // by path now, and renaming under it is decision 74's trap one process further out).
                self.freezeNameOnExternalWrite(current)

            case .reload:
                self.freezeNameOnExternalWrite(current)
                self.vault.load(current) { [weak self] result in
                    guard let self, case .loaded(let text, let hash) = result else { return }
                    guard current == self.currentFilename else { return }
                    self.bufferText = text
                    self.baselineHash = hash
                    let noteState = self.state.value.note(current)
                    self.editor.call(
                        "loadNote",
                        [current, text, min(noteState.caretOffset, text.utf16.count), noteState.isPinned]
                    )
                }

            case .writeConflictSibling:
                self.freezeNameOnExternalWrite(current)
                // Push our version out now; `VaultIO.write` sees the mismatch and makes the sibling.
                self.flush(trigger: .reloadPending)
            }
        }
    }

    /// Decision 103's freeze list: an external write ends the name's freedom to move.
    private func freezeNameOnExternalWrite(_ filename: String) {
        guard unsettledName == filename else { return }
        unsettledName = nil
    }

    /// Decision 105a: the open note was evicted, so fetch it back and adopt it.
    ///
    /// Routed into the paths `open()` already has rather than new ones — the same
    /// `.downloading` banner, the same `vault.download`, the same `adopt`.
    private func reloadEvictedNote(_ filename: String) {
        // Unsaved edits over bytes we have never seen is decision 8's case exactly, and the answer is
        // already written: flush, and `VaultIO.write` sees `.evicted` and makes the conflict sibling
        // rather than destroying content that only exists on another machine. Downloading here would
        // replace the buffer with the remote text and take the unsaved edits with it.
        guard bufferHash == baselineHash else {
            flush(trigger: .reloadPending)
            return
        }

        // FSEvents bursts arrive in twos and threes; without this the pane starts a second download
        // on top of the first and the banner flickers between them.
        guard !isDownloadingCurrent else { return }
        isDownloadingCurrent = true

        freezeNameOnExternalWrite(filename)
        showBanner(.downloading)
        vault.download(filename) { [weak self] result in
            guard let self else { return }
            self.isDownloadingCurrent = false
            guard filename == self.currentFilename else { return }
            if case .loaded(let text, let hash) = result {
                self.adopt(filename: filename, text: text, hash: hash, recordingHistory: false)
            } else {
                self.showBanner(.problem("Could not download \(filename) from iCloud."))
            }
        }
    }

    /// Decision 105b: writes out iCloud's own losing versions as ordinary siblings.
    ///
    /// The banner is the one decision 8 already ships, and the loser is a normal note in a flat
    /// vault — so this adds no UI at all. Silent when there is nothing, which is nearly always.
    private func harvestConflicts(of filename: String) {
        vault.harvestConflicts(filename) { [weak self] written in
            guard let self, !written.isEmpty else { return }
            self.showBanner(.conflict)
            self.refreshSwitcherIfOpen()
        }
    }

    /// Follows the open note when something outside Pane renamed its file.
    ///
    /// Today this **silently duplicates the note**: `vaultChanged` only reacts when the burst names
    /// the current filename, so a rename was ignored; the pane went on pointing at the dead name;
    /// and `VaultIO.write` takes `case .missing: break` — "recreating a note deleted elsewhere is
    /// fine" — and writes the old name back. You end up with both files, and `state.json` keeps the
    /// caret and the pin on the dead one.
    ///
    /// The fix is the move decision 25 already makes for a conflict sibling: the buffer follows its
    /// text. And then the name freezes, because the user has chosen one.
    private func followExternalRename(
        of filename: String,
        within burst: [String],
        otherwise: @escaping @MainActor () -> Void
    ) {
        guard let hash = baselineHash else {
            otherwise()
            return
        }

        vault.findRenamed(of: filename, among: burst, matching: hash) { [weak self] result in
            guard let self,
                  self.currentFilename == filename,
                  self.baselineHash == hash
            else { return }
            switch result {
            case .renamed(let moved):
                self.repoint(from: filename, to: moved)
                // The user has chosen a name (decision 103's freeze list).
                self.unsettledName = nil
            case .missing:
                otherwise()
            case .originalPresent:
                break
            }
        }
    }

    /// Decision 13: a vault that is simply gone must never be silently recreated.
    /// The three call sites that only want the side effect: a failed read or write is often the
    /// vault having moved, and decision 13 says ask rather than recreate.
    private func checkVaultStillThere() {
        // Never pop a modal vault chooser synchronously inside `flushAndDrain` (during quit or
        // Move Notes), which would block teardown or re-enter mid-move (222).
        guard !isDraining else { return }
        if vaultIsMissing() { onVaultMissing?() }
    }

    private func vaultIsMissing() -> Bool {
        var isDirectory: ObjCBool = false
        let vaultURL = vault.currentSession.url
        let exists = FileManager.default.fileExists(atPath: vaultURL.path, isDirectory: &isDirectory)
        return !exists || !isDirectory.boolValue
    }

    /// Decision 117: another machine deleted the note this pane has open.
    ///
    /// **The delete sticks.** Before this the note simply came back: the state entry stayed, nothing
    /// cancelled the pending write, and `VaultIO.write` recreated the file on the next keystroke
    /// with everything typed since. No text was lost, which is why it survived so long — but a
    /// delete made on one machine did not hold on the other, and neither person was told. Pane has
    /// no save button (decision 10 writes on a 500 ms debounce), so that recreation was never a
    /// decision anybody made; it was the app overruling a delete automatically and in silence.
    ///
    /// **Nothing is lost either.** If the buffer differs from what the vault last held, those edits
    /// exist nowhere else — the machine that deleted the note never saw them — so they go into
    /// Recently Deleted, which is the surface that already means "gone, and recoverable for 30 days"
    /// (decisions 20 and 35). If the buffer matches disk there is nothing only this machine has, and
    /// nothing is written: the note is already in *that* machine's Recently Deleted, and a second
    /// copy here would be one the reader never made.
    ///
    /// Then a toast names what happened and the pane moves on, exactly as it does after ⌃X.
    private func noteDeletedElsewhere(_ filename: String) {
        // First, and before anything can schedule another one: stop the write that would put the
        // file back. Same ordering argument as `delete` — all vault I/O is one serial queue, and a
        // write landing after this would recreate the note, which is the bug this method exists to
        // fix wearing its original face.
        writeTimer?.cancel()
        writeTimer = nil
        queuedWrites.removeAll { $0.filename == filename }
        if activeRenameDialogFilename == filename { activeRenameDialogFilename = nil }

        let unsavedEdits = baselineHash != nil && bufferHash != baselineHash
        let text = bufferText
        let title = MarkdownDocument.title(of: text)

        // The buffer is no longer bound to a file, so nothing downstream can flush it back.
        currentFilename = nil
        baselineHash = nil
        bufferText = ""
        unsettledName = nil
        state.update { $0.notes.removeValue(forKey: filename) }
        onPinsChanged?()

        let finish: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            // A toast that names the note, not a banner (decision 176): the banner is the row about
            // the note under it, and this one would sit over the next note saying it was deleted.
            // The event first, so a long title is what the ellipsis takes.
            self.showNews(title.isEmpty ? "Deleted on another device" : "Deleted on another device: \(title)")
            self.openLastUsedNote()
            self.refreshSwitcherIfOpen()
        }

        if unsavedEdits {
            vault.keepDeleted(filename, text: text) { _ in finish() }
        } else {
            vault.forgetIndexed(filename) { finish() }
        }
    }

    // MARK: - Switcher

    private func refreshSwitcherIfOpen() {
        guard switcherIsOpen, !switcherShowsDeleted else { return }
        sendRows(query: lastQuery)
    }

    private func sendDeletedRows() {
        let session = vault.currentSession
        vault.deletedRows { [weak self] rows in
            guard let self, self.vault.isCurrent(session) else { return }
            self.editor.callJSON("showDeleted", [EditorWebView.encode(rows)]) { [weak self] in
                guard let self, self.vault.isCurrent(session) else { return }
                self.deletedListSessionID = session.id
            }
        }
    }

    private var lastQuery = ""

    private func sendRows(query: String) {
        lastQuery = query
        let session = vault.currentSession
        vault.rows(
            query: query,
            state: state.value,
            current: currentFilename,
            order: settings.value.noteOrder
        ) { [weak self] snapshot in
            guard let self, self.vault.isCurrent(session) else { return }
            // Arm `switcherSessionID` only after WebContent has finished rendering these rows so
            // any `postMessage` already in transit from the previous vault is still dropped (222).
            self.editor.callJSON(
                "showNotes",
                [
                    EditorWebView.encode(snapshot.rows),
                    String(snapshot.total),
                    EditorWebView.encode(snapshot.query),
                ]
            ) { [weak self] in
                guard let self, self.vault.isCurrent(session) else { return }
                self.switcherSessionID = session.id
            }
        }
    }

    // MARK: - History

    /// Notes visited in this pane, oldest first; `historyIndex` points at the one on screen.
    ///
    /// ⌘[ and ⌘] are the reference's keys, verified on the running app — it carries the feature but
    /// exposes no ⌘K row for it, so Pane does the same and decision 17's panel stays at fourteen.
    ///
    /// In memory rather than in `state.json`: this describes one sitting with the app, and a Back
    /// that reaches across a relaunch into notes you have forgotten visiting is a worse answer than
    /// one that starts fresh. It is also the reason there is no schema change here.
    private var history: [String] = []
    private var historyIndex = -1

    /// Long enough that Back never runs out in a real session, short enough to stay a rounding error
    /// in a process that runs for weeks.
    private static let historyLimit = 50

    private func recordVisit(_ filename: String) {
        // Opening something new from the middle of the history discards what was ahead, exactly as a
        // browser does: those entries describe a future that has now not happened.
        if historyIndex >= 0, historyIndex < history.count - 1 {
            history.removeSubrange((historyIndex + 1)...)
        }
        guard history.last != filename else { return }
        history.append(filename)
        if history.count > Self.historyLimit { history.removeFirst(history.count - Self.historyLimit) }
        historyIndex = history.count - 1
    }

    func goBack() {
        guard historyIndex > 0 else { return }
        historyIndex -= 1
        open(history[historyIndex], recordingHistory: false)
    }

    func goForward() {
        guard historyIndex >= 0, historyIndex < history.count - 1 else { return }
        historyIndex += 1
        open(history[historyIndex], recordingHistory: false)
    }

    func openSwitcher() {
        if !isVisible { summon() }
        editor.call("openSwitcher")
    }

    func openActions() {
        if !isVisible { summon() }
        editor.call("openActions")
    }

    // MARK: - Banner

    /// Shows a concise problem banner (decision 76) from an app-level vault-switch guard (222).
    func showProblemBanner(_ message: String) {
        showBanner(.problem(message))
    }

    private func showBanner(_ banner: Banner) {
        automaticDownloadBannerToken = nil
        editor.call("showBanner", [banner.kind, banner.text])
    }

    /// A banner belongs to the note it was raised for, so loading a note clears it — with no
    /// exception, since news about a note that has left the pane is a toast (decision 176).
    private func hideBanner() {
        automaticDownloadBannerToken = nil
        editor.call("hideBanner")
    }

    // MARK: - Geometry

    /// The height the pane should be right now.
    ///
    /// With auto-sizing on that is the note's height; with it off it is the height the user dragged
    /// to, and the note scrolls (decision 40). **An open overlay overrides both**, because the
    /// switcher and ⌘K are drawn inside this window and a panel clipped by its own pane is not a
    /// size anyone asked for. Closing the overlay returns to whichever answer the mode gives.
    private var heightWanted: CGFloat {
        // The held height is the *current display's*, not the pane's — see
        // `PaneState.heldHeight(onDisplay:)`. Safe to read `panel.screen` here: every caller runs
        // with the pane on screen, and `applyContentHeight` declines outright when it is not.
        let held: Double? = (panel.screen ?? NSScreen.main)
            .flatMap { paneState.heldHeight(onDisplay: Self.displayKey($0)) }
        var wanted = paneState.autoSizing
            ? lastContentHeight
            : CGFloat(held ?? Double(lastContentHeight))
        if switcherIsOpen { wanted = max(wanted, switcherPaneHeight) }
        if actionsIsOpen { wanted = max(wanted, actionsPaneHeight) }
        return wanted
    }

    private func applyContentHeight(_ desired: CGFloat) {
        // Only while on screen. Offscreen the panel's frame is 30,000 points below every display, so
        // `grown` would measure it against a screen it is nowhere near and clamp every note to the
        // 120 pt minimum. The height is reconciled on the next summon instead.
        guard panel.isSummoned else { return }

        // Never while the user is dragging the resize handle. Auto-sizing and a live drag are two
        // things setting the same frame: the drag resizes the window, the web layer's ResizeObserver
        // reports a new content height, this sets the frame back, the observer fires again. The pane
        // flickers between the two answers for as long as the mouse is down. The drag's own height
        // is taken in `windowDidEndLiveResize`, so nothing is lost by staying out of the way.
        guard !panel.isResizing else { return }
        guard let screen = panel.screen ?? NSScreen.main else { return }
        let current = panel.rememberedFrame ?? panel.frame
        let effective = PanePanel.effectiveVisibleFrame(for: screen)

        // When auto-sizing is off, keep a manually positioned pane put — including while opening
        // or closing ⌘P / ⌘K — instead of shrinking it upward by `bottomMargin` (221).
        if !paneState.autoSizing {
            let next = PanelGeometry.manualAdjustedFrame(
                from: current,
                toDesiredHeight: desired,
                visibleFrame: effective
            )
            guard abs(next.height - current.height) >= 1 else { return }
            panel.applyHeight(next)
            return
        }

        let growth = PanelGeometry.grown(
            from: current,
            toContentHeight: desired,
            visibleFrame: effective
        )
        guard abs(growth.frame.height - current.height) >= 1 else { return }
        panel.applyHeight(growth.frame)
    }

    // MARK: - Settings

    func applySettings() {
        editor.isTranslucent = settings.value.translucentPanes
        panel.showsOnEverySpace = settings.value.showOnEverySpace
        applyHiddenFromCapture()
        // Not a setting — pane state — but this runs on `ready`, which is the one moment the web
        // layer needs telling. Its ⌘K label is otherwise wrong until the row is pressed once.
        editor.call("setAutoSizing", [paneState.autoSizing])
        editor.call("setOnEverySpace", [settings.value.showOnEverySpace])

        // The material picks its light or dark variant from the window's appearance, so the two have
        // to be told the same thing — otherwise a dark-mode pane gets a light blur behind dark text.
        panel.appearance = switch settings.value.appearance {
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        case .system: nil
        }

        editor.call(
            "applySettings",
            [[
                "appearance": settings.value.appearance.rawValue,
                "accent": settings.value.accent,
                "textSize": settings.value.textSize,
                "footerCount": settings.value.footerCount.rawValue,
                "translucent": settings.value.translucentPanes,
                "shortcuts": settings.value.shortcuts,
                // Decision 19: a theme is a CSS file, so what crosses the bridge is the file's
                // contents. Read here rather than fetched by the web layer — the page is loaded from
                // a file URL with read access scoped to the bundle, and widening that scope to reach
                // Application Support would be a much bigger hole than passing a string.
                "themeCSS": loadThemeCSS(),
            ]]
        )

        // `settings.json` reloads live (decision 32), and the switcher is the one surface whose
        // *content* a setting changes. An open list would otherwise keep the old order until it was
        // closed and reopened, which reads as the setting not having taken.
        if switcherIsOpen { sendRows(query: lastQuery) }
    }

    // MARK: - Hide from Screen Capture

    /// Frame 2a's "Hide While Screen Sharing", decided by decision 36.
    ///
    /// The design's label implies detection: notice a screen-sharing session, hide until it ends.
    /// `NSWindow.sharingType = .none` is better than that and simpler — the window is excluded from
    /// capture at the window-server level, so there is no session to detect, no race between the
    /// share starting and the pane reacting, and no Screen Recording permission, which decision 9
    /// would otherwise have made this row impossible to build at all.
    private func applyHiddenFromCapture() {
        let hidden = settings.value.hideFromScreenCapture
        panel.sharingType = hidden ? .none : .readOnly
        editor.call("setHiddenFromCapture", [hidden])
    }

    private func setHiddenFromCapture(_ hidden: Bool) {
        settings.update { $0.hideFromScreenCapture = hidden }
        // `settings.update` comes back through `applySettings`, but not synchronously, and the ⌘K
        // row's label is read the moment the panel next opens.
        applyHiddenFromCapture()

        // The one setting in Pane whose effect is invisible *by definition* — it changes what other
        // processes can see, so pressing ⇧⌘H changed nothing at all on screen and the only way to
        // find out whether it had worked was to take a screenshot. Same toast as ⌃X's, decision 50.
        editor.call(
            "showToast",
            [hidden ? "Hidden from screen capture" : "Visible in screen capture"]
        )
    }

    // MARK: - Export

    /// Frame 2a's Export…, and the one row whose meaning had to be decided rather than implemented
    /// (decision 37). The note is already a file the user owns, and Reveal in Finder already reaches
    /// it, so "export the markdown" would be a save panel wrapped around a copy they could make in
    /// the Finder. What they cannot get anywhere else is the *rendered* note.
    private func exportNote(text: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.html]
        panel.nameFieldStringValue = MarkdownDocument.title(of: text).isEmpty
            ? "Note.html"
            : "\(MarkdownDocument.title(of: text)).html"
        panel.canCreateDirectories = true
        panel.title = "Export Note"

        // The one place other than "choose vault" (decision 27) where Pane activates on purpose:
        // a save panel behind every other window is a hang as far as the user is concerned. And
        // activating is not enough on its own — the pane is `.floating`, so the panel came up behind
        // it with the Save button under its edge until `stepAside` (see `PanePanel`).
        PanePanel.stepAside()
        NSApp.activate(ignoringOtherApps: true)

        panel.begin { [weak self] response in
            PanePanel.resumeFloating()
            guard response == .OK, let url = panel.url, let self else { return }
            let html = MarkdownExport.html(
                from: text,
                title: MarkdownDocument.title(of: text),
                accent: self.settings.value.accent
            )
            try? html.data(using: .utf8)?.write(to: url, options: .atomic)
        }
    }

    /// The selected theme's stylesheet, or empty for Pane's own.
    ///
    /// Failure is silent and falls back to the default: a theme is a file the user dropped in a
    /// folder, so a malformed or deleted one is an ordinary Tuesday, not an error worth a banner.
    private func loadThemeCSS() -> String {
        let name = settings.value.markdownTheme
        guard !name.isEmpty else { return "" }
        let url = settings.themesFolder.appendingPathComponent(name)
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }
}

// MARK: - Web layer

extension PaneController: EditorWebViewDelegate {

    func editor(_ editor: EditorWebView, didReceive message: PaneMessage) {
        switch message {
        case .ready:
            editor.markReady()
            applySettings()
            if currentFilename == nil, !isDraft { openLastUsedNote() }

        case .edited(let text, let caret):
            guard editorSessionID == vault.currentSession.id else { return }
            if let filename = currentFilename, deletingFilenames.contains(filename) {
                // Keep Swift's buffer and a per-filename snapshot aligned with the editor without
                // scheduling a write behind the in-flight delete; if the delete or pre-delete save
                // fails (even after ⌘N), the abort/failure handler saves these bytes (222).
                bufferText = text
                lastReportedCaret = caret
                postDeleteEdits[filename] = (text: text, expectedHash: baselineHash)
                return
            }
            if (pendingVaultSwitchOpen || automaticDownloadBannerToken != nil),
               Self.hasNonWhitespace(text) {
                pendingVaultSwitchOpen = false
                clearAutomaticDownloadBannerIfShowing()
            }
            bufferText = text
            lastReportedCaret = caret
            if let filename = currentFilename {
                state.update { $0.recordCaret(filename, offset: caret) }
                vault.noteBufferChanged(filename: filename, text: text)
            }
            scheduleWrite()

        case .caret(let caret, let scrollLine):
            guard editorSessionID == vault.currentSession.id else { return }
            lastReportedCaret = caret
            guard let filename = currentFilename else { return }
            state.update { $0.recordCaret(filename, offset: caret, scrollLine: scrollLine) }

        case .requestNotes(let query):
            switcherShowsDeleted = false
            sendRows(query: query)

        case .openNote(let filename):
            guard switcherSessionID == vault.currentSession.id else { return }
            open(filename)

        case .createNote(let title):
            if title.isEmpty {
                guard editorSessionID == vault.currentSession.id else { return }
            } else {
                guard switcherSessionID == vault.currentSession.id else { return }
            }
            createNote(title: title)

        case .togglePin(let filename):
            if switcherIsOpen {
                guard switcherSessionID == vault.currentSession.id else { return }
            } else {
                guard editorSessionID == vault.currentSession.id else { return }
                if let filename, filename != currentFilename { return }
            }
            togglePin(filename)

        case .deleteNote(let filename):
            if switcherIsOpen {
                guard switcherSessionID == vault.currentSession.id else { return }
            } else {
                guard editorSessionID == vault.currentSession.id, filename == currentFilename else { return }
            }
            delete(filename)

        case .close:
            dismiss()

        // All three of these go through `heightWanted` rather than working out a height themselves.
        // Doing the arithmetic here was how closing an overlay came to ignore the mode: it handed
        // back the *note's* height, so a pane the user had dragged small stayed at panel height once
        // the note was taller than the drag — and, worse, typing resized a pane whose whole point
        // was that it had stopped resizing.
        case .contentHeight(let height):
            lastContentHeight = height
            applyContentHeight(heightWanted)

        case .switcherOpen(let open, let height):
            switcherIsOpen = open
            if !open { switcherShowsDeleted = false }
            // Zero on open, because the rows are a round trip away and there is nothing to measure
            // yet; the first render sends the real one. Holding the previous value until then keeps
            // a re-opened switcher from collapsing the pane for a frame.
            if !open {
                switcherPaneHeight = 0
            } else if height > 0 {
                switcherPaneHeight = PanelGeometry.paneHeight(forOverlay: height)
            }
            applyContentHeight(heightWanted)

        case .actionsOpen(let open, let height):
            actionsIsOpen = open
            // Its height is measured rather than assumed, because filtering changes it. What the
            // pane grows to is not that plus two literals — see `paneHeight(forOverlay:)`, which
            // grows to a height the placement rule in overlay.ts is happy with.
            actionsPaneHeight = open ? PanelGeometry.paneHeight(forOverlay: height) : 0
            applyContentHeight(heightWanted)

        case .renameFile:
            guard editorSessionID == vault.currentSession.id else { return }
            renameFileByHand()

        case .revealInFinder:
            guard editorSessionID == vault.currentSession.id, let filename = currentFilename else { return }
            NSWorkspace.shared.activateFileViewerSelecting(
                [vault.currentSession.url.appendingPathComponent(filename)]
            )

        case .openLink(let target):
            // Decline quietly. There is nothing to say that the note does not already say — the
            // link is on screen — and decision 76's test is whether a string names what happened.
            // "Nothing happened" does not.
            guard let url = LinkTarget.resolve(target) else { return }
            NSWorkspace.shared.open(url)

        case .openSettings:
            onOpenSettings?()

        case .copyAsMarkdown(let text):
            // The markdown *is* the note (decision 5), so there is nothing to convert — which is the
            // whole reason frame 2a has this row where Raycast has "copy deeplink".
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)

        case .exportNote(let text):
            exportNote(text: text)

        case .toggleHideFromCapture:
            setHiddenFromCapture(!settings.value.hideFromScreenCapture)

        case .toggleAutoSizing:
            toggleAutoSizing()

        case .toggleSpaceBehaviour:
            let now = !settings.value.showOnEverySpace
            settings.update { $0.showOnEverySpace = now }
            // Decision 73's rule, reached by a second route: what this changes is invisible until
            // you switch Space, so without a line the key reads as having done nothing at all.
            editor.call("showToast", [now ? "Showing on every Space" : "Keeping to this Space"])

        case .toggleFooterCount:
            // Read out of the store *before* the update, never inside the closure: `settings.update`
            // holds a modifying access for the length of it, so `settings.value` in there is a
            // simultaneous read of the same storage and Swift traps the process on the spot. Every
            // other toggle here spells the value out first for this reason (`toggleSpaceBehaviour`);
            // this one did not, and the crash is invisible to every suite because it needs the
            // message to actually arrive from a running pane.
            let next = settings.value.footerCount.other
            // No toast and no label to correct: the number itself changes under the pointer, which
            // is the whole of the feedback decision 73 asks for.
            settings.update { $0.footerCount = next }

        case .duplicateNote(let text):
            guard editorSessionID == vault.currentSession.id else { return }
            duplicate(text: text)

        case .requestDeleted:
            switcherShowsDeleted = true
            sendDeletedRows()

        case .restoreDeleted(let storedName):
            guard deletedListSessionID == vault.currentSession.id else { return }
            vault.restoreDeleted(storedName) { [weak self] restored in
                guard let self, let restored else { return }
                // Opening it is the point. A restore that puts the note back but leaves you looking
                // at a different one makes you go and find it again.
                self.open(restored)
            }

        case .navigate(let back):
            back ? goBack() : goForward()

        case .textSize(let action):
            // Clamped to the same bounds `Settings` enforces on a hand-edited file, so the keyboard
            // and the file cannot disagree about what is a legal size. Writing it through
            // `settings.update` is what persists it and pushes it back down via `applySettings`.
            settings.update {
                switch action {
                case "in": $0.textSize = min($0.textSize + 1, Settings.textSizeRange.upperBound)
                case "out": $0.textSize = max($0.textSize - 1, Settings.textSizeRange.lowerBound)
                default: $0.textSize = Settings().textSize
                }
            }

        case .forgetDeleted(let storedName):
            guard deletedListSessionID == vault.currentSession.id else { return }
            let session = vault.currentSession
            vault.forgetDeleted(storedName) { [weak self] ok in
                guard let self, ok, self.vault.isCurrent(session) else { return }
                // The list stays open — purging is a tidying pass, and closing the panel after each
                // one would make clearing several a chore. Re-fetch rather than removing the row in
                // the web layer, so what is on screen is the folder rather than our idea of it.
                self.sendDeletedRows()
            }

        case .dragRegions(let titleBar, let exclusions, let close):
            editor.setDragRegions(titleBar: titleBar, exclusions: exclusions, close: close)
            // The dot may have moved under a stationary pointer — the pin entering the bar, the
            // pane resizing. Same reason `summon` seeds hover rather than waiting for an event.
            refreshCloseHover()

        case .headingMenu(let button, let level):
            showHeadingMenu(below: button, current: level)
        }
    }

    /// The format bar's heading list, as a real menu hanging below the button.
    ///
    /// Native for two reasons the web layer cannot solve. It has to render *past the pane's bottom
    /// edge* — the format bar is the last row, and anything drawn in the web view is clipped to the
    /// window, which is why the DOM version had to open upward over the note. And it has to go away
    /// on its own: an outside click, Escape, the app deactivating, the pane being dismissed. AppKit
    /// owns all of that; hand-rolling it in the page means remembering every one of those cases.
    private final class HeadingMenuOrigin {
        let sessionID: UUID
        let draftGeneration: Int
        let filename: String?

        init(sessionID: UUID, draftGeneration: Int, filename: String?) {
            self.sessionID = sessionID
            self.draftGeneration = draftGeneration
            self.filename = filename
        }
    }

    private func showHeadingMenu(below button: CGRect, current: Int?) {
        guard inputPauseCount == 0, !switcherIsOpen, !actionsIsOpen,
              editorSessionID == vault.currentSession.id
        else { return }
        let origin = HeadingMenuOrigin(
            sessionID: vault.currentSession.id,
            draftGeneration: draftGeneration,
            filename: currentFilename
        )
        let menu = NSMenu()
        menu.autoenablesItems = false

        for level in 1...3 {
            let item = NSMenuItem(
                title: "Heading \(level)",
                action: #selector(chooseHeading(_:)),
                keyEquivalent: "\(level)"
            )
            item.keyEquivalentModifierMask = [.option, .command]
            item.target = self
            item.tag = level
            item.representedObject = origin
            // A tick on the level the caret is already in, so the menu reports state as well as
            // offering actions.
            item.state = current == level ? .on : .off
            menu.addItem(item)
        }

        // CSS pixels, top-left origin, into the view's bottom-left coordinates. The anchor is the
        // button's bottom-left corner, so the menu drops from directly under it — and AppKit flips it
        // upward by itself when the pane is close enough to the bottom of the screen that it would
        // not fit.
        let anchor = CGPoint(x: button.minX, y: editor.bounds.height - button.maxY)
        menu.popUp(positioning: nil, at: anchor, in: editor)
    }

    @objc private func chooseHeading(_ sender: NSMenuItem) {
        guard inputPauseCount == 0, !switcherIsOpen, !actionsIsOpen,
              let origin = sender.representedObject as? HeadingMenuOrigin,
              origin.sessionID == vault.currentSession.id,
              editorSessionID == origin.sessionID,
              draftGeneration == origin.draftGeneration,
              currentFilename == origin.filename
        else { return }
        editor.call("setHeadingLevel", [sender.tag])
        restoreFocusIfVisible()
    }
}

// MARK: - Window

extension PaneController: NSWindowDelegate {

    /// A drag is what turns auto-sizing off — decision 40, and Raycast Notes' behaviour exactly.
    ///
    /// Only a *drag* reaches here: programmatic `setFrame` fires no live-resize notification. So
    /// this is unambiguously the user stating a height, and the only reading of that which is not a
    /// lie is "stop resizing my window". Under the old floor rule this method recorded the height
    /// and then immediately grew back past it on any note taller than the pane.
    ///
    /// An overlay is not a statement of intent: the switcher and ⌘K resize the pane themselves, and
    /// dragging while one is open would otherwise pin the pane at panel height forever.
    /// The pill goes away for the length of the drag and comes back at the new bottom edge.
    ///
    /// Leaving it up would pin it to where the pane's bottom *was*, so it would sit in the middle of
    /// the window being resized — and no mouse-moved events arrive during a drag to correct it,
    /// because the pointer is reported as dragging rather than moving.
    func windowWillStartLiveResize(_ notification: Notification) {
        autoSizeBadge.suppressDuringResize()
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        defer { refreshAutoSizeBadge() }
        guard !switcherIsOpen, !actionsIsOpen else { return }

        var pane = paneState
        pane.autoSizing = false
        pane.manualHeight = Double(panel.frame.height)
        paneState = pane
        rememberFrame()

        // The mode changed without anyone pressing the row, so the row's label is now a lie until
        // it is told. This is the only path that turns auto-sizing off silently, which is exactly
        // why it is the one that must announce it.
        editor.call("setAutoSizing", [false])
    }

    /// ⇧⌘/ — frame 2a's thirteenth row, and Raycast's key for it.
    ///
    /// Turning it back on drops the dragged height, so the pane immediately fits its note again;
    /// that snap is the feedback that the mode changed.
    func toggleAutoSizing() {
        var pane = paneState
        pane.autoSizing.toggle()
        pane.manualHeight = pane.autoSizing ? nil : Double(panel.frame.height)
        paneState = pane

        editor.call("setAutoSizing", [pane.autoSizing])
        applyContentHeight(heightWanted)
        rememberFrame()
    }

    var isAutoSizing: Bool { paneState.autoSizing }

    // MARK: - The auto-size pill

    /// Watches the pointer only while the pane is on screen.
    ///
    /// Two monitors because one is not enough: the global one sees events delivered to *other* apps,
    /// which is where the pointer is most of the time given Pane never activates (decision 9), and
    /// the local one sees events that land on the pane itself. Neither needs a permission — the
    /// accessibility gate is on keyboard taps, not mouse observation.
    private func startTrackingResizeEdge() {
        guard mouseMonitors.isEmpty else { return }
        let refresh: @Sendable (NSEvent) -> Void = { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.refreshAutoSizeBadge() } }
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved], handler: refresh) {
            mouseMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved], handler: { event in
            refresh(event)
            return event
        }) {
            mouseMonitors.append(local)
        }
    }

    private func stopTrackingResizeEdge() {
        for monitor in mouseMonitors { NSEvent.removeMonitor(monitor) }
        mouseMonitors.removeAll()
        autoSizeBadge.hide()
    }

    /// Hover state, decided in Swift rather than in the page.
    ///
    /// The web layer's own `mouseenter`/`mouseleave` only fired once the pane had been clicked: a
    /// WKWebView in a window that is not key gets no mouse events at all, so the chrome stayed dim
    /// no matter where the pointer went — in exactly the situation decision 41 exists for, which is
    /// the pane sitting over another app you are working in. These monitors already watch the
    /// pointer for the pill and do not care which app is active, so hover comes from the same place.
    private func refreshHover() {
        guard panel.isSummoned else { return }
        let inside = isPointerOnPane(NSEvent.mouseLocation)
        if inside != isHovered {
            isHovered = inside
            editor.call("setHover", [inside])
        }
        // Outside the guard on purpose: the pointer moving *within* an already-hovered pane is
        // precisely the movement that takes it onto the dot, and an early return here would mean the
        // dot only ever lit on the stroke that entered the window.
        refreshCloseHover()
        refreshPointer()
    }

    /// Decision 120: the page is told where the pointer is, so the tooltip can name what is under it.
    ///
    /// The same read as `refreshHover` and `refreshCloseHover`, generalised. Those two exist because
    /// the page receives no mouse events in Pane's real configuration, and each fixed one control by
    /// pushing Swift's answer in; the tooltip is the third thing with that problem and it had gone
    /// unnoticed because it works perfectly once the pane has been clicked — which is the one state
    /// nobody tests, since the point of the pane is that you never have to click it.
    ///
    /// Sent on every move rather than on enter and leave: the page decides which control it is over,
    /// and a bare "still inside" tells it nothing about moving from ⌘P to ⌘K.
    private func refreshPointer() {
        guard panel.isSummoned, isHovered, let p = editor.pointerInPage() else { return }
        editor.call("setPointer", [Double(p.x), Double(p.y)])
    }

    /// Decision 107: the close dot lights when the pointer is on it.
    ///
    /// Same read as `refreshHover`, one control down. `:hover` cannot do this — measured on
    /// 2026-09-01: with the pane in its real configuration (an accessory app's non-activating panel,
    /// not key, another app frontmost) the page received **zero** `mousemove` events with the cursor
    /// parked on the dot, and `:hover` matched nothing. The same probe with an ordinary key, active
    /// window saw 22 moves and eight `:hover` matches, so that is the app's situation rather than
    /// the apparatus. It is decision 41's finding exactly, which is why the plumbing was already here.
    private func refreshCloseHover() {
        let inside = isHovered
            && panel.isSummoned
            && (editor.closeButtonScreenRect()?.contains(NSEvent.mouseLocation) ?? false)
        guard inside != isCloseHovered else { return }
        isCloseHovered = inside
        editor.call("setCloseHover", [inside])
    }

    private func refreshAutoSizeBadge() {
        refreshHover()
        guard panel.isSummoned else {
            autoSizeBadge.hide()
            return
        }
        // Never over an open overlay: the switcher and ⌘K own the pane's whole height while they are
        // up, so the pill would be captioning a panel rather than the note.
        let frame = panel.frame
        let pointer = NSEvent.mouseLocation
        let near = !switcherIsOpen && !actionsIsOpen
            && AutoSizeBadge.isNearResizeEdge(pointer, of: frame)
            && isExposed(PanelGeometry.bottomEdgeProbe(nearest: pointer, of: frame))
        autoSizeBadge.update(near: frame, autoSizing: paneState.autoSizing, visible: near)
    }

    /// Decision 181: the pointer is on the pane only where the pane can be seen. Another app's
    /// floating window, Pane's own Settings, or the pane being on another Space all leave the
    /// rectangle where it was and the pane out of reach.
    private func isPointerOnPane(_ point: CGPoint) -> Bool {
        panel.isSummoned && panel.frame.contains(point) && isExposed(point)
    }

    /// The window a click at `point` would reach is the pane's. Click-through windows, the pill
    /// among them, are not counted.
    private func isExposed(_ point: CGPoint) -> Bool {
        NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0) == panel.windowNumber
    }

    /// Rule 3, "stay put": the drag is the only thing that moves a pane, so the drag is the only
    /// thing worth recording. Persisting here rather than only at dismiss means the position also
    /// survives a crash or a force-quit.
    func windowDidMove(_ notification: Notification) {
        guard panel.isSummoned else { return }
        rememberFrame()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        editor.call("setFocused", [true])
    }

    func windowDidResignKey(_ notification: Notification) {
        editor.call("setFocused", [false])
        // Decision 10's second immediate flush. Clicking away from the pane is exactly the moment a
        // half-typed thought must already be on disk.
        flush(trigger: .lostFocus)
        state.save()
    }
}
