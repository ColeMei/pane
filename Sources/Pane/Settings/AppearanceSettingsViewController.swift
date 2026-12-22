import AppKit
import PaneKit

/// Design frame 3b — the Appearance tab.
///
/// Decision 19 is what makes the theme row worth building: **a theme is a CSS file in a folder.** The
/// dropdown lists whatever is in the themes folder, so Typora-style theming arrives with no new UI
/// and no new code whenever somebody drops a stylesheet in there. That is the entire mechanism.
@MainActor
final class AppearanceSettingsViewController: NSViewController {

    private let settings: SettingsStore

    private var appearanceControl: NSSegmentedControl!
    private var swatches: [AccentSwatchButton] = []
    private var themePopUp: NSPopUpButton!
    private var sizeField: NSTextField!
    private var stepper: NSStepper!
    private var translucent: AccentSwitch!
    /// The sample note, which shows what the rows under it do (258).
    let preview = NotePreview()

    init(settings: SettingsStore) {
        self.settings = settings
        super.init(nibName: nil, bundle: nil)
        title = "Appearance"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    private static let appearances: [Settings.Appearance] = [.system, .light, .dark]

    override func loadView() {
        let form = SettingsForm()
        form.full(preview)

        form.separator()
        appearanceControl = SettingsForm.segments(
            ["System", "Light", "Dark"], target: self, action: #selector(appearanceChanged)
        )
        form.row("Appearance", appearanceControl)

        swatches = Settings.accentOptions.map { option in
            let swatch = AccentSwatchButton(hex: option.hex, name: option.name)
            swatch.target = self
            swatch.action = #selector(accentChanged(_:))
            return swatch
        }
        let swatchRow = NSStackView(views: swatches)
        swatchRow.spacing = 8
        form.row("Accent", swatchRow)

        themePopUp = SettingsForm.popUp([], target: self, action: #selector(themeChanged))
        let openThemes = NSButton(title: "Open Folder", target: self, action: #selector(openThemesFolder))
        openThemes.isBordered = false
        openThemes.contentTintColor = .secondaryLabelColor
        openThemes.font = .systemFont(ofSize: 12)
        openThemes.setAccessibilityLabel("Open Themes Folder")
        form.row("Theme", openThemes, themePopUp)

        stepper = NSStepper()
        stepper.minValue = Settings.textSizeRange.lowerBound
        stepper.maxValue = Settings.textSizeRange.upperBound
        stepper.increment = 1
        stepper.valueWraps = false
        stepper.target = self
        stepper.action = #selector(textSizeChanged)
        sizeField = NSTextField(labelWithString: "")
        sizeField.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        sizeField.alignment = .right
        sizeField.widthAnchor.constraint(equalToConstant: 44).isActive = true
        form.row("Text size", SettingsForm.note("⌘+  ⌘−"), sizeField, stepper)

        translucent = form.toggle("Translucent") { [weak self] on in
            self?.settings.update { $0.translucentPanes = on }
        }

        view = form.makeContentView()
        reloadThemes()
        refresh(settings.value)
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        // Someone may have dropped a CSS file in since the window was last opened, and the folder is
        // the entire interface for adding one.
        reloadThemes()
        // The look may have changed while another tab was showing.
        preview.reload()
    }

    func settingsChanged(_ new: Settings) {
        refresh(new)
    }

    private func refresh(_ current: Settings) {
        guard let appearanceControl else { return }
        appearanceControl.selectedSegment = Self.appearances.firstIndex(of: current.appearance) ?? 0
        for swatch in swatches { swatch.isChosen = swatch.hex == current.accent }
        // The stepper as well: ⌘+ in the pane moved the size and the next click here jumped back.
        stepper.doubleValue = current.textSize
        sizeField.stringValue = "\(Int(current.textSize)) pt"
        translucent.isOn = current.translucentPanes
        selectTheme(current.markdownTheme)
        if view.window?.isVisible == true { preview.reload() }
    }

    // MARK: - Themes

    private var themeFiles: [String] = []

    private func reloadThemes() {
        let folder = settings.themesFolder
        themeFiles = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasSuffix(".css") && !$0.hasPrefix(".") }
            .sorted()

        themePopUp?.removeAllItems()
        // "Default", not "Pane Default". Every item in this window is Pane's; saying so on one of
        // them is the app naming itself inside its own settings.
        // Through the menu: `addItem(withTitle:)` drops an earlier item of the same name, so a file
        // called Default.css moved every theme by one (262).
        themePopUp?.menu?.addItem(NSMenuItem(title: "Default", action: nil, keyEquivalent: ""))
        for file in themeFiles {
            let name = (file as NSString).deletingPathExtension
            themePopUp?.menu?.addItem(NSMenuItem(title: name, action: nil, keyEquivalent: ""))
        }
        selectTheme(settings.value.markdownTheme)
    }

    private func selectTheme(_ filename: String) {
        guard let index = themeFiles.firstIndex(of: filename) else {
            themePopUp?.selectItem(at: 0)
            return
        }
        themePopUp?.selectItem(at: index + 1)
    }

    @objc private func openThemesFolder() {
        let folder = settings.themesFolder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    // MARK: - Actions

    @objc private func appearanceChanged(_ sender: NSSegmentedControl) {
        let choice = Self.appearances[sender.selectedSegment]
        settings.update { $0.appearance = choice }
    }

    @objc private func accentChanged(_ sender: AccentSwatchButton) {
        settings.update { $0.accent = sender.hex }
    }

    @objc private func themeChanged(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        let file = index == 0 ? "" : themeFiles[index - 1]
        settings.update { $0.markdownTheme = file }
    }

    @objc private func textSizeChanged(_ sender: NSStepper) {
        settings.update { $0.textSize = Double(sender.integerValue) }
    }
}

/// One accent dot, drawn as the design draws it: a filled circle, and a ring around the chosen one.
///
/// A custom button rather than `NSColorWell` because the design offers a fixed set rather than the
/// whole colour space — decision 22 reserves accent for interactive state, and a free-for-all picker
/// invites an accent that fails against the pane's material.
@MainActor
final class AccentSwatchButton: NSButton {

    let hex: String

    var isChosen = false {
        didSet { needsDisplay = true }
    }

    init(hex: String, name: String) {
        self.hex = hex
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        title = ""
        setButtonType(.momentaryChange)
        toolTip = name
        setAccessibilityLabel(name)
        widthAnchor.constraint(equalToConstant: 22).isActive = true
        heightAnchor.constraint(equalToConstant: 22).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func draw(_ dirtyRect: NSRect) {
        let colour = NSColor(hex: hex) ?? .controlAccentColor
        let dot = bounds.insetBy(dx: 3, dy: 3)

        colour.setFill()
        NSBezierPath(ovalIn: dot).fill()

        guard isChosen else { return }
        // A gap between the dot and the ring, so the ring reads as selection rather than as a border
        // the swatch always had.
        colour.setStroke()
        let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.75, dy: 0.75))
        ring.lineWidth = 1.5
        ring.stroke()
    }
}

extension NSColor {
    /// `#rgb` or `#rrggbb`, which is what `Settings.accent` holds because the value's other consumer
    /// is CSS.
    convenience init?(hex: String) {
        var digits = Substring(hex)
        guard digits.first == "#" else { return nil }
        digits = digits.dropFirst()

        if digits.count == 3 {
            digits = Substring(digits.flatMap { [$0, $0] })
        }
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else { return nil }

        self.init(
            srgbRed: CGFloat((value >> 16) & 0xff) / 255,
            green: CGFloat((value >> 8) & 0xff) / 255,
            blue: CGFloat(value & 0xff) / 255,
            alpha: 1
        )
    }
}
