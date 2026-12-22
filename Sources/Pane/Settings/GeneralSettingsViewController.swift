import AppKit
import PaneKit

/// Design frame 2c — the General tab.
///
/// Everything here is about how Pane behaves before you have typed anything: how you summon it, how
/// it goes away, and whether it announces itself in the menu bar and the Dock.
///
/// One thing the frame draws that this tab does not: "Notes folder". Turn 2 put it here, and Turn 3
/// then added a whole Storage tab that opens with the same control. Two Change… buttons onto the
/// same open panel is a duplicate rather than a convenience, so it lives in Storage — the tab named
/// after it — and this tab ends at the Dock.
@MainActor
final class GeneralSettingsViewController: NSViewController {

    private let settings: SettingsStore
    private var recorder: HotkeyRecorderView!
    private var noteOrder: NSPopUpButton!

    init(settings: SettingsStore) {
        self.settings = settings
        super.init(nibName: nil, bundle: nil)
        title = "General"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let form = SettingsForm(labelWidth: 170)
        let current = settings.value

        // ---- summon ------------------------------------------------------------------------
        recorder = HotkeyRecorderView(hotkey: current.summonHotkey)
        recorder.onRecord = { [weak self] hotkey in
            self?.settings.update { $0.summonHotkey = hotkey }
        }
        let recorderRow = NSStackView(views: [recorder])
        recorderRow.orientation = .horizontal
        recorderRow.spacing = 8
        form.row("Summon hotkey", recorderRow)

        // ---- dismiss -----------------------------------------------------------------------
        let toggles = SettingsForm.radio(
            "Same hotkey toggles", target: self, action: #selector(dismissModeChanged), tag: 0
        )
        let escOnly = SettingsForm.radio(
            "Esc only", target: self, action: #selector(dismissModeChanged), tag: 1
        )
        (current.dismissMode == .sameHotkeyToggles ? toggles : escOnly).state = .on
        form.row("Dismiss", stacked: [toggles, escOnly])

        form.separator()

        // ---- launch ------------------------------------------------------------------------
        let login = SettingsForm.checkbox(
            "Start Pane at login", target: self, action: #selector(launchAtLoginChanged)
        )
        login.state = current.launchAtLogin ? .on : .off
        form.row("Launch", login)

        let menuBar = SettingsForm.checkbox(
            "Show menu bar icon", target: self, action: #selector(showMenuBarIconChanged)
        )
        menuBar.state = current.showMenuBarIcon ? .on : .off
        form.row("", menuBar)

        // No Spaces row. `showOnEverySpace` is a ⌘K toggle (decision 93) and ⌘K is where the pane's
        // own toggles live — the format bar, auto-sizing and hiding from screen capture all persist
        // to `settings.json` exactly the same way and none of them has a row here. This one had
        // both, with the labels the opposite way round: a checkbox reading "Show on every Space"
        // above a row reading "Keep on This Space", which reads as two features and was reported as
        // two. The row goes; the setting, the ⌘K row and ⌥⌘S are untouched.

        // ---- switcher order ----------------------------------------------------------------
        // Behaviour, not appearance, so it is here rather than in Appearance: it changes which note
        // ⌘P puts under your finger, which is the same kind of question as how the pane is dismissed.
        noteOrder = SettingsForm.popUp(
            Settings.NoteOrder.allCases.map(\.label), target: self, action: #selector(noteOrderChanged)
        )
        noteOrder.selectItem(at: Settings.NoteOrder.allCases.firstIndex(of: current.noteOrder) ?? 0)
        form.row("Sort notes", noteOrder)

        let spelling = SettingsForm.checkbox(
            "Check spelling", target: self, action: #selector(checkSpellingChanged)
        )
        spelling.state = current.checkSpelling ? .on : .off
        form.row("Writing", spelling)

        // ---- dock --------------------------------------------------------------------------
        let dock = SettingsForm.checkbox(
            "Show Dock icon", target: self, action: #selector(showDockIconChanged)
        )
        dock.state = current.showDockIcon ? .on : .off
        form.row("Dock", dock)

        // ---- updates -----------------------------------------------------------------------
        // The switch on the **network call**, not on the notice — which is why it is a row at all.
        // Decision 126 says a setting whose control already lives in ⌘K does not get a second
        // entrance here; this one has no other entrance, and it is the only thing in Pane that
        // talks to the network (decisions 94, 136). Somebody who wants an app that makes no
        // requests should be able to have one without editing JSON.
        let updates = SettingsForm.checkbox(
            "Check for updates", target: self, action: #selector(checkForUpdatesChanged)
        )
        updates.state = current.checkForUpdates ? .on : .off
        form.row("Updates", updates)

        view = form.makeContentView()
    }

    @objc private func checkSpellingChanged(_ sender: NSButton) {
        settings.update { $0.checkSpelling = sender.state == .on }
    }

    @objc private func noteOrderChanged(_ sender: NSPopUpButton) {
        let cases = Settings.NoteOrder.allCases
        guard sender.indexOfSelectedItem >= 0, sender.indexOfSelectedItem < cases.count else { return }
        settings.update { $0.noteOrder = cases[sender.indexOfSelectedItem] }
    }

    /// Keeps the recorder honest when the hotkey changed somewhere else — a hand edit to
    /// `settings.json` while this window is open, or Restore Defaults on the Shortcuts tab.
    func settingsChanged(_ new: Settings) {
        recorder?.setHotkey(new.summonHotkey)
        if let index = Settings.NoteOrder.allCases.firstIndex(of: new.noteOrder) {
            noteOrder?.selectItem(at: index)
        }
    }

    // MARK: - Actions

    @objc private func dismissModeChanged(_ sender: NSButton) {
        settings.update { $0.dismissMode = sender.tag == 0 ? .sameHotkeyToggles : .escapeOnly }
    }

    @objc private func launchAtLoginChanged(_ sender: NSButton) {
        settings.update { $0.launchAtLogin = sender.state == .on }
    }

    @objc private func checkForUpdatesChanged(_ sender: NSButton) {
        settings.update { $0.checkForUpdates = sender.state == .on }
    }

    @objc private func showMenuBarIconChanged(_ sender: NSButton) {
        settings.update { $0.showMenuBarIcon = sender.state == .on }
    }

    @objc private func showDockIconChanged(_ sender: NSButton) {
        settings.update { $0.showDockIcon = sender.state == .on }
    }
}
