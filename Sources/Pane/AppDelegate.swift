import AppKit
import PaneKit
import ServiceManagement

/// Wires the app together and owns everything with a process lifetime.
///
/// Deliberately thin. The pane knows how to be a pane, the vault service knows how to touch files,
/// and this type knows only the order things have to happen in on launch — which is the one piece of
/// logic that genuinely belongs to "the application" rather than to any part of it.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private let settings = SettingsStore()
    private let state = StateStore()

    private var vault: VaultService!
    private var pane: PaneController!
    private var menuBar: MenuBarController!
    private var hotkey: GlobalHotkey!
    private var watcher: VaultWatcher?
    private var settingsWindow: SettingsWindowController?
    private let updater = AppUpdater()

    /// Where `vault` is currently pointed, so a settings change can tell a vault move from any other
    /// edit. Read back from the service instead would mean hopping onto its queue to answer a
    /// question the main actor already knows.
    private var currentVaultURL: URL?
    private var lastUseDiskIndexSetting: Bool = true
    private var pendingVaultSwitchToken: UUID?
    private var isTerminating = false
    private var isFirstLaunch = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        applyDockIcon()

        // Decision 13, and the order matters: the vault has to be resolved before anything tries to
        // read a note out of it, and "create it" is only ever allowed to happen once.
        guard prepareVault() else { return }

        vault = VaultService(
            vault: settings.value.vaultURL,
            cacheDirectory: try? SQLiteNoteIndex.standardCacheDirectory(),
            useDiskIndex: settings.value.useDiskIndex
        )
        currentVaultURL = settings.value.vaultURL
        lastUseDiskIndexSetting = settings.value.useDiskIndex
        pane = PaneController(vault: vault, state: state, settings: settings)
        pane.opensWhenLoaded = isFirstLaunch
        pane.onPinsChanged = { [weak self] in self?.refreshMenuBar() }
        pane.onVaultMissing = { [weak self] in self?.handleVaultMissing() }
        pane.onOpenSettings = { [weak self] in self?.openSettingsWindow() }
        pane.onSummoned = { [weak self] in
            self?.checkForUpdateIfDue()
            self?.reconcileVaultIfStale()
        }

        installMenuBarItem()
        installHotkey()
        startWatching()
        startBackgroundReconcile()
        applyLaunchAtLogin()

        settings.onChange = { [weak self] new in self?.settingsChanged(new) }
        // Decision 12's promise — "changing the hotkey is a one-line edit" — only holds if the edit
        // takes effect. The Settings window is the ordinary way in now, but the file is still there
        // and still documented, so it still has to work.
        settings.watchForHandEdits()

        pruneStateForMissingNotes()

        // Decision 20's retention, enforced at the only moment it can be: Pane is not running most
        // of the time, so there is no timer that could have fired. Launch is when the clock is read.
        vault.purgeDeleted(keepingDays: settings.value.recentlyDeletedDays)

        installPresetThemes()
    }

    /// Copies the bundled preset themes into the Themes folder, the first time there is no folder.
    ///
    /// Decision 19 says a theme is a CSS file in a folder, and the folder shipped empty — so the
    /// mechanism existed and had nothing in it to select, which reads as a feature that does not
    /// work rather than one waiting for you to write CSS. The presets are the worked examples.
    ///
    /// **Only when the folder is absent**, never file by file. A preset the user deleted is a
    /// decision, and an app that puts it back every launch is arguing with them; a preset they
    /// edited is theirs, and overwriting it would be worse. Absent folder means first run — or a
    /// user who cleared it out entirely, who gets them back, which is the one case where restoring
    /// is the friendlier reading.
    private func installPresetThemes() {
        let folder = settings.themesFolder
        guard let bundled = Bundle.main.resourceURL?.appendingPathComponent("Themes") else { return }
        guard !FileManager.default.fileExists(atPath: folder.path) else {
            PresetThemes.refresh(in: folder, from: bundled)
            return
        }
        guard let presets = try? FileManager.default.contentsOfDirectory(
                at: bundled, includingPropertiesForKeys: nil
            )
        else { return }

        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for preset in presets where preset.pathExtension == "css" {
            try? FileManager.default.copyItem(
                at: preset,
                to: folder.appendingPathComponent(preset.lastPathComponent)
            )
        }
    }

    // MARK: - Settings

    /// Re-applies everything after a settings change, from either the window or a hand edit.
    ///
    /// Everything, rather than a diff: there are a dozen settings and re-applying all of them costs
    /// less than the bookkeeping to know which one moved — and gets the case where several changed at
    /// once, which Restore Defaults does by design.
    private func settingsChanged(_ new: Settings) {
        // The vault path is the one setting that is not a preference — it is which files the app is
        // looking at. Everything else here re-applies in place; this has to re-point the service,
        // restart the watcher and reopen a note, in that order.
        //
        // Missing from the first version of this method, which made decision 32's promise a
        // half-truth: every key in settings.json reloaded live except the one whose stale value is
        // most visible, and a hand-edited vaultPath silently did nothing until the next launch.
        if new.vaultURL.standardizedFileURL != currentVaultURL?.standardizedFileURL {
            requestVaultSwitch(to: new.vaultURL)
        }
        if new.useDiskIndex != lastUseDiskIndexSetting {
            lastUseDiskIndexSetting = new.useDiskIndex
            vault?.setUseDiskIndex(new.useDiskIndex)
            startBackgroundReconcile()
        }

        if hotkey?.registered != new.summonHotkey { installHotkey() }
        applyMenuShortcuts()
        applyDockIcon()
        applyLaunchAtLogin()
        applyMenuBarIconVisibility()
        pane?.applySettings()
        settingsWindow?.settingsChanged(new)
        menuBar?.rebuild(hotkey: new.summonHotkey)
        // Shortening the retention should take effect now rather than at the next launch — the
        // reason someone reaches for that control is usually that they want something gone.
        vault?.purgeDeleted(keepingDays: new.recentlyDeletedDays)
    }

    /// Decision 16's window, replacing the settings *file* the menu item used to open.
    ///
    /// That substitute was honest while there was no window — better than an item greyed out for a
    /// whole release — and it retires here rather than lingering as a second way to do the same job.
    private func openSettingsWindow() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(
                settings: settings,
                activeVaultURL: { [weak self] in
                    guard let self else { return URL(fileURLWithPath: Settings.defaultVaultPath) }
                    return self.vault?.currentSession.url ?? self.settings.value.vaultURL
                },
                // Before *Move Notes* moves anything, so what is on screen is written while the
                // buffer still points at a file that exists (decision 73).
                //
                // And *waited for*. `flush` enqueues on the vault queue and returns; the two vault
                // re-points either side of this one get away with that because `setVault` is on
                // that same queue, so the enqueued write is ordered before it for free — which is
                // what their comments say. `moveNotes` is plain `FileManager` on the main thread
                // and joins no queue, so there the ordering has to be taken rather than inherited:
                // without the drain the files move first, the queued write then lands in the old
                // vault under a name no longer in it, `VaultIO.write` reads that as missing and
                // recreates it, and the old folder is left holding the newest text while the moved
                // copy is stale and the pane reloads showing the stale one.
                onWillMoveNotes: { [weak self] in
                    guard let self else { return .failed }
                    // Flush and wait for the write lane before moving files; a timed-out or failed
                    // drain stops the move instead of racing it (140, 222).
                    return self.pane.flushAndDrain(trigger: .noteSwitched)
                },
                onUpdateStatus: { [weak self] in self?.recordUpdateStatus($0) },
                onInstallUpdate: { [weak self] in self?.installUpdate($0) },
                onShowWelcome: { [weak self] in self?.pane?.showWelcomeNote() },
                onPreview: { [weak self] in self?.pane?.previewStyle(width: $0, completion: $1) }
            ) { [weak self] url in
                self?.switchVault(to: url) ?? false
            }
        }
        settingsWindow?.present()
    }

    /// The Dock icon is off by default (Pane lives in the menu bar) and switches the activation
    /// policy at runtime rather than through `Info.plist`, so turning it on does not need a relaunch.
    private func applyDockIcon() {
        let wanted: NSApplication.ActivationPolicy = settings.value.showDockIcon ? .regular : .accessory
        guard NSApp.activationPolicy() != wanted else { return }
        NSApp.setActivationPolicy(wanted)
    }

    private func applyMenuBarIconVisibility() {
        if settings.value.showMenuBarIcon {
            if menuBar == nil { installMenuBarItem() }
        } else {
            menuBar = nil
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        isTerminating = true
        // Decision 10's third immediate flush, drained on the dedicated write lane so an in-flight
        // search or index scan never causes quit to lose edits or drafts (62, 222). Bounded at 2 s
        // per decision 62 so a broken filesystem never hangs quit.
        let outcome = pane?.flushAndDrain(trigger: .quitting) ?? .drained
        if outcome != .drained {
            NSLog("Pane: pending save did not finish before quit (%@)", String(describing: outcome))
        }
        state.save()
        watcher?.stop()
        // Close the disposable SQLite cache cleanly, purging deleted note text and checkpointing
        // WAL (decision 227; PLAN-0.8.0 §7 item 6c), bounded so quit never hangs (decision 62).
        vault?.shutdown(timeout: 2.0)
    }

    /// Acknowledges any in-flight WebContent `.edited` messages before draining and switching vaults
    /// in response to a hand-edited `settings.json` (222).
    private func requestVaultSwitch(to url: URL) {
        let target = url.standardizedFileURL
        guard target != currentVaultURL?.standardizedFileURL else { return }
        let token = UUID()
        pendingVaultSwitchToken = token

        let rollbackSettings: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.pane?.restoreFocusIfVisible()
            if let oldURL = self.currentVaultURL,
               self.settings.value.vaultURL.standardizedFileURL != oldURL.standardizedFileURL {
                // Keep settings.json aligned with the active session without clobbering
                // unrelated preferences from the same hand edit (222).
                self.settings.update { $0.vaultPath = Self.tildified(oldURL) }
            }
        }

        let finish: @MainActor (Bool) -> Void = { [weak self] acknowledged in
            guard let self, self.pendingVaultSwitchToken == token else { return }
            self.pendingVaultSwitchToken = nil
            guard self.settings.value.vaultURL.standardizedFileURL == target else { return }
            guard acknowledged else {
                self.pane?.showProblemBanner(
                    "Could not switch notes folder: the editor did not respond in time."
                )
                rollbackSettings()
                return
            }
            if !self.switchVault(to: url) {
                rollbackSettings()
            }
        }

        if let pane {
            pane.prepareForVaultSwitch(completion: finish)
        } else {
            finish(true)
        }
    }

    /// Switches the active vault to `url` through one path (56, 140, 222).
    ///
    /// Flushes and drains pending writes against the old session first. If the drain times out or
    /// fails (except during missing-vault recovery, where the old folder is already gone), keeps
    /// the old session and buffer intact rather than discarding unsaved edits.
    @discardableResult
    private func switchVault(
        to url: URL,
        force: Bool = false,
        allowUnsavedSwitch: Bool = false,
        openLastUsed: Bool = true
    ) -> Bool {
        pendingVaultSwitchToken = nil
        let target = url.standardizedFileURL
        guard force || target != currentVaultURL?.standardizedFileURL else { return true }

        if !allowUnsavedSwitch {
            let outcome = pane?.flushAndDrain(trigger: .noteSwitched) ?? .drained
            if outcome != .drained {
                pane?.showProblemBanner(
                    outcome == .timedOut
                        ? "Could not switch notes folder: a save did not finish in time."
                        : "Could not switch notes folder: a save failed."
                )
                return false
            }
        }

        currentVaultURL = url
        _ = vault?.setVault(url)
        pane?.resetForVaultSwitch()
        startWatching()
        startBackgroundReconcile()
        if openLastUsed {
            pane?.openLastUsedNote(fromVaultSwitch: true)
        }
        refreshMenuBar()
        return true
    }

    private static func tildified(_ url: URL) -> String {
        let home = NSHomeDirectory()
        let path = url.standardizedFileURL.path
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    /// Pane has no Dock icon by default, but if `showDockIcon` is on, clicking it should summon
    /// rather than do nothing.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        pane?.summon()
        return true
    }

    // MARK: - Vault

    /// - Returns: false when the app cannot continue without the user choosing a folder, in which
    ///   case the chooser has been put on screen and launch resumes from its completion.
    private func prepareVault() -> Bool {
        let url = settings.value.vaultURL
        switch VaultLifecycle.situation(vault: url, everCreated: state.value.vaultEverCreated) {
        case .ready:
            state.update { $0.vaultEverCreated = true }
            return true

        case .firstLaunch:
            do {
                let text = WelcomeNote.text(for: settings.value)
                let welcome = try VaultLifecycle.create(vault: url, welcome: text)
                state.update {
                    $0.vaultEverCreated = true
                    $0.recordOpen(welcome, at: Date())
                    $0.recordCaret(welcome, offset: WelcomeNote.caret(in: text))
                }
                isFirstLaunch = true
                return true
            } catch {
                presentVaultChooser(
                    message: "Pane could not create a notes folder at \(url.path).",
                    detail: error.localizedDescription
                )
                return false
            }

        case .vaultMissing(let missing):
            presentVaultChooser(
                message: "Pane can't find your notes folder.",
                detail: """
                    It was at \(missing.path) and isn't there now. Pane won't create a new one on \
                    top of it — that would look exactly like an empty vault whether your notes are \
                    safe elsewhere or not. Choose where they are, or pick a new folder to start again.
                    """
            )
            return false

        case .pathIsNotADirectory(let path):
            presentVaultChooser(
                message: "Your notes folder is a file.",
                detail: "\(path.path) exists but isn't a folder. Choose a folder for your notes."
            )
            return false
        }
    }

    private func handleVaultMissing() {
        guard !isTerminating else { return }
        guard case .vaultMissing = VaultLifecycle.situation(
            vault: settings.value.vaultURL,
            everCreated: state.value.vaultEverCreated
        ) else { return }

        presentVaultChooser(
            message: "Pane can't find your notes folder.",
            detail: "It was at \(settings.value.vaultURL.path) and isn't there now."
        )
    }

    /// The "choose vault" state (decision 13), as a panel rather than a designed pane.
    ///
    /// The design record never drew this one and the brief says so. Using AppKit's own alert and open
    /// panel here is a deliberate choice, not a shortcut: this is the one moment Pane is allowed to
    /// activate, the user is at their least patient, and a familiar system dialog says "your files
    /// are a filesystem problem, and you are in charge of it" better than bespoke chrome would.
    private func presentVaultChooser(message: String, detail: String) {
        NSApp.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Choose Folder…")
        alert.addButton(withTitle: "Quit \(BuildProfile.appName)")

        guard PanePanel.steppingAside({ alert.runModal() }) == .alertFirstButtonReturn else {
            NSApp.terminate(nil)
            return
        }

        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Use This Folder"
        panel.message = "Choose the folder your notes live in."

        guard PanePanel.steppingAside({ panel.runModal() }) == .OK, let chosen = panel.url else {
            presentVaultChooser(message: message, detail: detail)
            return
        }

        if vault != nil {
            // The previous vault folder is already gone (`.vaultMissing`), so bypass the drain
            // guard, preserve all unsaved snapshots across the recovery switch, and save them into
            // the chosen folder as unique new notes without overwriting existing files (222).
            let unsavedRecoveries = pane?.unsavedRecoverySnapshot() ?? []
            switchVault(
                to: chosen,
                force: true,
                allowUnsavedSwitch: true,
                openLastUsed: unsavedRecoveries.isEmpty
            )
            if !unsavedRecoveries.isEmpty {
                pane?.restoreUnsavedRecovery(unsavedRecoveries)
            }
        }
        settings.update { $0.vaultPath = chosen.path }
        state.update { $0.vaultEverCreated = true }

        if vault == nil {
            applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        }
    }

    private func startBackgroundReconcile() {
        let session = vault.currentSession
        vault.startBackgroundReconcile(
            onProgress: { [weak self] indexed, total in
                guard let self, self.vault.isCurrent(session) else { return }
                self.pane?.reconcileProgress(indexed: indexed, total: total)
            },
            completion: { [weak self] _ in
                guard let self, self.vault.isCurrent(session) else { return }
                self.pane?.refreshSwitcherForIndexUpdate()
                self.refreshMenuBar()
            }
        )
    }

    private func reconcileVaultIfStale() {
        let session = vault.currentSession
        vault?.reconcileIfStale(
            maxAge: 600,
            onProgress: { [weak self] indexed, total in
                guard let self, self.vault.isCurrent(session) else { return }
                self.pane?.reconcileProgress(indexed: indexed, total: total)
            },
            completion: { [weak self] _ in
                guard let self, self.vault.isCurrent(session) else { return }
                self.pane?.refreshSwitcherForIndexUpdate()
                self.refreshMenuBar()
            }
        )
    }

    private func startWatching() {
        watcher?.stop()
        let session = vault.currentSession
        let watcher = VaultWatcher { [weak self] batch in
            let names = VaultWatcher.noteFilenames(in: batch.paths)
            guard batch.needsFullReconcile || !names.isEmpty else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.vault.isCurrent(session) else { return }
                    if batch.needsFullReconcile {
                        self.startBackgroundReconcile()
                        if !names.isEmpty {
                            self.pane?.vaultChanged(filenames: names, refreshSwitcherNow: false)
                        }
                    } else {
                        // Layer 2 (PLAN-0.8.0 D3): re-check changed paths on disk without reading
                        // meaning into event flags, then refresh an open ⌘P and menu bar titles.
                        self.pane?.vaultChanged(filenames: names, refreshSwitcherNow: false)
                        self.vault.reconcilePaths(names) { [weak self] in
                            guard let self, self.vault.isCurrent(session) else { return }
                            self.pane?.refreshSwitcherForIndexUpdate()
                            self.refreshMenuBar(changed: Set(names))
                        }
                    }
                }
            }
        }
        watcher.start(watching: session.url)
        self.watcher = watcher
    }

    /// Drops caret offsets and pins for notes that are no longer in the vault.
    ///
    /// Only ever from a listing that succeeded, and never for a note that is merely evicted —
    /// `AppState.forgetNotes` documents why: a slow sync is not a deletion. Snapshots keys known
    /// when the scan started so notes created, renamed, restored, or conflicted on `writeQueue`
    /// while `present()` scans on `indexQueue` are never pruned (222).
    private func pruneStateForMissingNotes() {
        let knownAtStart = Set(state.value.notes.keys)
        vault.present { [weak self] present in
            guard let self, !present.isEmpty else { return }
            let addedSinceStart = Set(self.state.value.notes.keys).subtracting(knownAtStart)
            var keep = present.union(addedSinceStart)
            if let current = self.pane?.currentFilename { keep.insert(current) }
            self.state.update { $0.forgetNotes(missingFrom: keep) }
            self.refreshMenuBar()
        }
    }

    // MARK: - Hotkey

    private func installHotkey() {
        hotkey = GlobalHotkey { [weak self] in self?.pane.toggle() }

        guard hotkey.register(settings.value.summonHotkey) else {
            let combo = settings.value.summonHotkey.displayString
            NSLog("Pane: could not register %@ — another app already owns it", combo)

            // Not fatal, and not a modal on launch either: the menu bar item still summons the pane,
            // and an app that blocks the screen at login over a hotkey conflict is worse than one
            // you have to click once.
            menuBar?.rebuild(hotkey: settings.value.summonHotkey)
            return
        }
    }

    // MARK: - Menu bar

    private func installMenuBarItem() {
        guard settings.value.showMenuBarIcon else { return }

        menuBar = MenuBarController(hotkey: settings.value.summonHotkey)
        menuBar.pinnedNotes = { [weak self] in self?.pinnedNotes() ?? [] }
        menuBar.onShow = { [weak self] in self?.pane.summon() }
        menuBar.onNewNote = { [weak self] in
            self?.pane.summon()
            self?.pane.createNote(title: "")
        }
        menuBar.onBrowse = { [weak self] in self?.pane.openSwitcher() }
        menuBar.onActions = { [weak self] in self?.pane.openActions() }
        menuBar.onSettings = { [weak self] in self?.openSettingsWindow() }
        // Installs in place when this build can (part 2), and opens the release page when it cannot:
        // a build from before Sparkle, a scratch build, or an install that just failed.
        menuBar.onUpdate = { [weak self] in self?.installUpdate($0) }
        // An item installed after a check has already run — the icon can be switched back on in
        // Settings — starts out knowing what the last check found.
        menuBar.setUpdateAvailable(latestAvailableVersion)
        // Summon first: the pinned section exists so a pinned note is one click away from anywhere,
        // and opening one into a pane that is still offscreen would be a click that does nothing.
        menuBar.onOpenNote = { [weak self] filename in
            self?.pane.summon()
            self?.pane.open(filename)
        }
    }

    // MARK: - Updates

    /// The newer version the last check found, re-derived from `state.json` on the way out.
    ///
    /// **Persisted, and compared again here.** Held only in memory it vanished on relaunch and the
    /// menu bar item — the half that is supposed to wait — did not come back until the next daily
    /// check, up to a day later. Re-comparing rather than trusting the stored string is what makes
    /// upgrading clear it immediately: the file still says `v0.6.6` on the first launch of v0.6.6,
    /// and `ReleaseCheck.pending` answers nil, so nothing is shown.
    private var latestAvailableVersion: String? {
        ReleaseCheck.pending(
            remembered: state.value.availableUpdate, running: UpdateChecker.runningVersion
        )
    }

    /// Asks GitHub whether there is a newer release, at most once a day, on summon.
    ///
    /// **Decision 136, and it amends decision 94's "nothing on launch, nothing scheduled".** The
    /// half that survives is the important one: this is not a timer and not a launch hook, so it
    /// only ever runs with somebody at the keyboard — a summon is a keypress. It only asks; nothing
    /// is downloaded or installed until somebody presses "Update to X…", and nothing about the
    /// machine is sent.
    ///
    /// The notice is in two parts on purpose. The **toast** is the part that fires: once a day, on
    /// the summon that ran the check, for as long as the running build is behind. A badge on a menu
    /// bar icon is not something you can count on being seen — the icon may not fit in a crowded
    /// menu bar, and `showMenuBarIcon` can be off. The **menu item and the dot** are the part that
    /// waits, and they are derived from the comparison rather than from a flag, so they cannot be
    /// stale.
    private func checkForUpdateIfDue() {
        guard ReleaseCheck.shouldCheck(
            enabled: settings.value.checkForUpdates,
            lastChecked: state.value.lastUpdateCheck
        ) else { return }

        // Stamped before the request rather than after it, so a machine that is offline all week
        // asks once a day rather than on every summon.
        state.update { $0.lastUpdateCheck = Date() }

        UpdateChecker.fetchStatus { [weak self] status in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.recordUpdateStatus(status)
                    self.announceUpdate()
                }
            }
        }
    }

    /// "Update to X…", from the menu bar item or the About tab.
    ///
    /// Installs in place when this build can (`AppUpdater`), and opens the version's release page
    /// when it cannot — a scratch build, or an install that just failed.
    private func installUpdate(_ version: String) {
        let page = UpdateChecker.releasePage(for: version)
        guard updater.isAvailable else {
            NSWorkspace.shared.open(page)
            return
        }
        updater.onFallback = { NSWorkspace.shared.open(page) }
        updater.checkForUpdates()
    }

    /// Where every check's answer goes, whichever caller asked — the summon check above, or the
    /// button under Settings → About.
    ///
    /// The button used to keep its answer to itself: it said "v0.6.6 is available" and the menu bar
    /// never lit. It also stamps the daily check, because pressing it *is* a check, so the summon
    /// after it does not ask again — and does not toast what the reader was just told.
    private func recordUpdateStatus(_ status: ReleaseCheck.Status) {
        // `$0` inside the block, never `state.value`: reading the store during `state.update` is a
        // simultaneous access to storage already held for modification, and Swift traps the
        // process (decision 124, found by pressing the word count once).
        state.update {
            $0.availableUpdate = ReleaseCheck.remembered(after: status, previously: $0.availableUpdate)
            $0.lastUpdateCheck = Date()
        }
        menuBar?.setUpdateAvailable(latestAvailableVersion)
    }

    /// The daily toast, while there is something newer.
    ///
    /// From what is remembered, not from this check's answer alone: a check that could not reach
    /// the network on the day still knows what yesterday's found, and saying it again is the point.
    ///
    /// Named, and nothing after it (decision 76). Where to get it is the menu bar item; the toast's
    /// job is to say there is something.
    ///
    /// Only into a pane that is actually on screen. The check runs on summon, so it normally is —
    /// but the answer arrives over the network, and a dismissal in that second would otherwise fire
    /// a notice into a parked window where nobody would ever see it. Skipped, it comes round again
    /// with tomorrow's check.
    private func announceUpdate() {
        guard let version = latestAvailableVersion, pane.isVisible else { return }
        pane.showToast("Pane \(version) is available", dwell: PaneController.newsDwell)
    }

    /// Note titles by filename, kept warm for the menu bar.
    ///
    /// The menu builds synchronously when it opens, and a title is the first line of a file — so it
    /// has to already be here. Refreshed whenever the vault changes, which is also the only time it
    /// can go stale.
    private var titles: [String: String] = [:]

    private func refreshMenuBar(changed: Set<String> = []) {
        let pinned = Set(state.value.notes.filter(\.value.isPinned).keys)
        // Skip indexQueue entirely when nothing is pinned (223).
        guard !pinned.isEmpty else {
            titles = [:]
            menuBar?.rebuild(hotkey: settings.value.summonHotkey)
            return
        }
        vault.titles(for: pinned, refreshing: pinned.intersection(changed)) { [weak self] titles in
            guard let self else { return }
            self.titles = titles
            self.menuBar?.rebuild(hotkey: self.settings.value.summonHotkey)
        }
    }

    private func pinnedNotes() -> [(filename: String, title: String)] {
        state.value.notes
            .filter(\.value.isPinned)
            .sorted { ($0.value.lastOpened ?? .distantPast) > ($1.value.lastOpened ?? .distantPast) }
            .map { (filename: $0.key, title: titles[$0.key] ?? "") }
    }

    // MARK: - Login item

    private func applyLaunchAtLogin() {
        do {
            switch (settings.value.launchAtLogin, SMAppService.mainApp.status) {
            case (true, .enabled), (false, .notRegistered), (false, .notFound):
                break
            case (true, _):
                try SMAppService.mainApp.register()
            case (false, _):
                try SMAppService.mainApp.unregister()
            }
        } catch {
            NSLog("Pane: could not update the login item — %@", String(describing: error))
        }
    }

    // MARK: - Main menu

    /// An accessory app never shows a menu bar, but `NSApp.mainMenu` is still what routes ⌘C, ⌘V and
    /// ⌘Z to the first responder. Without this the pane would be a text editor you cannot paste into.
    private func installMainMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "Settings…",
            action: #selector(openSettings),
            keyEquivalent: ","
        ).target = self
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: "Quit \(BuildProfile.appName)",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appItem.submenu = appMenu
        main.addItem(appItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        newNoteItem = fileMenu.addItem(withTitle: "New Note", action: #selector(newNote), keyEquivalent: "")
        newNoteItem?.target = self
        browseNotesItem = fileMenu.addItem(withTitle: "Browse Notes…", action: #selector(browseNotes), keyEquivalent: "")
        browseNotesItem?.target = self
        applyMenuShortcuts()
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close Pane", action: #selector(closePane), keyEquivalent: "w").target = self
        fileItem.submenu = fileMenu
        main.addItem(fileItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        // ⇧⌥⌘V — macOS's "Paste and Match Style", under the name the right-click menu uses (218, 241). Routed through the responder chain so it
        // works in the editor, overlays and Settings alike, bypassing URL-to-link wrapping in the note.
        let pastePlain = editMenu.addItem(
            withTitle: "Paste as Plain Text",
            action: #selector(NSTextView.pasteAsPlainText(_:)),
            keyEquivalent: "v"
        )
        pastePlain.keyEquivalentModifierMask = [.command, .option, .shift]
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)

        NSApp.mainMenu = main
    }

    /// The two File-menu items whose keys are rebindable. See `applyMenuShortcuts`.
    private var newNoteItem: NSMenuItem?
    private var browseNotesItem: NSMenuItem?

    /// Points the File menu at whatever New Note and Browse Notes are actually bound to.
    ///
    /// These were `keyEquivalent: "n"` and `"p"`, spelled here and nowhere near
    /// `Settings.shortcutActions` — so they were the two rebindable actions that could not be
    /// rebound. Recording a new key in the Shortcuts tab moved the editor's binding and left the
    /// menu holding ⌘N, which means the old key kept working and the recorder could not free it.
    /// Exactly the class of defect decisions 47 and 49 are about: a key printed in one place and
    /// meaning something else in another.
    private func applyMenuShortcuts() {
        let map: [(NSMenuItem?, String)] = [
            (newNoteItem, "newNote"),
            (browseNotesItem, "browseNotes"),
        ]
        for (item, action) in map {
            guard let item else { continue }
            guard let combo = Settings.menuKeyEquivalent(for: settings.value.shortcut(action)) else {
                // A binding this cannot express — the item keeps its title and loses its key rather
                // than advertising one it does not have.
                item.keyEquivalent = ""
                item.keyEquivalentModifierMask = []
                continue
            }
            item.keyEquivalent = combo.key
            var mask: NSEvent.ModifierFlags = []
            if combo.modifiers.contains(.command) { mask.insert(.command) }
            if combo.modifiers.contains(.shift) { mask.insert(.shift) }
            if combo.modifiers.contains(.option) { mask.insert(.option) }
            if combo.modifiers.contains(.control) { mask.insert(.control) }
            item.keyEquivalentModifierMask = mask
        }
    }

    @objc private func newNote() {
        pane?.summon()
        pane?.createNote(title: "")
    }

    @objc private func browseNotes() {
        pane?.openSwitcher()
    }

    @objc private func closePane() {
        pane?.dismiss()
    }

    @objc private func openSettings() {
        openSettingsWindow()
    }
}
