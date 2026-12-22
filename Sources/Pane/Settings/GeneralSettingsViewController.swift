import AppKit
import PaneKit

/// Settings › General: the hotkey, how notes are listed and written, and how Pane sits on the Mac (258).
///
/// No row for what ⌘K already switches — every Space, the format bar, auto-sizing, screen capture (93, 126).
@MainActor
final class GeneralSettingsViewController: NSViewController {
    private let settings: SettingsStore
    private var recorder: HotkeyRecorderView!
    private var dismiss: NSSegmentedControl!
    private var noteOrder: NSPopUpButton!
    private var toggles: [(control: AccentSwitch, key: WritableKeyPath<Settings, Bool>)] = []

    private static let dismissModes: [Settings.DismissMode] = [.sameHotkeyToggles, .escapeOnly]

    init(settings: SettingsStore) {
        self.settings = settings
        super.init(nibName: nil, bundle: nil)
        title = "General"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let form = SettingsForm()
        func toggle(_ label: String, _ key: WritableKeyPath<Settings, Bool>) {
            let control = form.toggle(label) { [weak self] on in
                self?.settings.update { $0[keyPath: key] = on }
            }
            toggles.append((control, key))
        }

        recorder = HotkeyRecorderView(hotkey: settings.value.summonHotkey)
        recorder.onRecord = { [weak self] hotkey in self?.settings.update { $0.summonHotkey = hotkey } }
        form.row("Summon hotkey", recorder)
        dismiss = SettingsForm.segments(["Same hotkey", "Esc only"], target: self, action: #selector(dismissChanged))
        form.row("Dismiss with", dismiss)

        form.separator()
        noteOrder = SettingsForm.popUp(
            Settings.NoteOrder.allCases.map(\.label), target: self, action: #selector(noteOrderChanged)
        )
        form.row("Sort notes by", noteOrder)
        toggle("Check spelling", \.checkSpelling)

        form.separator()
        toggle("Show in menu bar", \.showMenuBarIcon)
        toggle("Show in Dock", \.showDockIcon)
        toggle("Start at login", \.launchAtLogin)
        // The switch on the network call itself, the only one Pane makes (94, 136).
        toggle("Check for updates", \.checkForUpdates)

        view = form.makeContentView()
        settingsChanged(settings.value)
    }

    /// `settings.json` can be edited by hand with this window open (32), so every control follows it.
    func settingsChanged(_ new: Settings) {
        guard isViewLoaded || recorder != nil else { return }
        recorder.setHotkey(new.summonHotkey)
        dismiss.selectedSegment = Self.dismissModes.firstIndex(of: new.dismissMode) ?? 0
        noteOrder.selectItem(at: Settings.NoteOrder.allCases.firstIndex(of: new.noteOrder) ?? 0)
        for toggle in toggles { toggle.control.isOn = new[keyPath: toggle.key] }
    }

    @objc private func dismissChanged(_ sender: NSSegmentedControl) {
        let mode = Self.dismissModes[sender.selectedSegment]
        settings.update { $0.dismissMode = mode }
    }

    @objc private func noteOrderChanged(_ sender: NSPopUpButton) {
        let cases = Settings.NoteOrder.allCases
        guard cases.indices.contains(sender.indexOfSelectedItem) else { return }
        settings.update { $0.noteOrder = cases[sender.indexOfSelectedItem] }
    }
}
