import AppKit

/// The one row style every tab uses (258): cards of rows, the label on the left, the control on the right.
@MainActor
final class SettingsForm {
    /// Every tab is this wide, because `NSTabViewController` sizes the window to the tab showing (98).
    static let contentWidth: CGFloat = 540
    static let contentInset: CGFloat = 24
    static let cardWidth = contentWidth - 2 * contentInset
    static let rowHeight: CGFloat = 38
    static let rowInset: CGFloat = 14

    private let page = NSStackView()
    private var card: CardView?

    init() {
        page.orientation = .vertical
        page.alignment = .leading
        page.spacing = 14
        page.translatesAutoresizingMaskIntoConstraints = false
        // The window is as tall as its tallest tab, and that height is not the rows' to share out.
        page.setHuggingPriority(.required, for: .vertical)
    }

    // MARK: - Rows

    /// The next row starts a new card.
    func separator() { card = nil }

    /// Small text above the next card.
    func header(_ text: String) {
        separator()
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .secondaryLabelColor
        let holder = NSStackView(views: [label])
        holder.edgeInsets = NSEdgeInsets(top: 4, left: Self.rowInset, bottom: 0, right: 0)
        page.addArrangedSubview(holder)
        page.setCustomSpacing(6, after: holder)
    }

    /// `controls` sit at the right, in order. The last is the setting, so it carries the label for VoiceOver.
    func row(_ label: String, _ controls: NSView...) {
        let text = NSTextField(labelWithString: label)
        text.font = .systemFont(ofSize: 13)
        text.setContentCompressionResistancePriority(.required, for: .horizontal)
        controls.last?.setAccessibilityLabel(label)
        let line = NSStackView(views: [text, NSView()] + controls)
        line.orientation = .horizontal
        line.alignment = .centerY
        line.spacing = 8
        line.edgeInsets = NSEdgeInsets(top: 0, left: Self.rowInset, bottom: 0, right: Self.rowInset - 2)
        line.heightAnchor.constraint(equalToConstant: Self.rowHeight).isActive = true
        full(line)
    }

    func toggle(_ label: String, _ change: @escaping (Bool) -> Void) -> AccentSwitch {
        let made = AccentSwitch(onChange: change)
        row(label, made)
        return made
    }

    /// A view the width of the card.
    func full(_ view: NSView) {
        let target = card ?? CardView()
        if card == nil {
            page.addArrangedSubview(target)
            target.widthAnchor.constraint(equalToConstant: Self.cardWidth).isActive = true
            card = target
        } else {
            let line = HairlineView()
            target.addArrangedSubview(line)
            NSLayoutConstraint.activate([
                line.heightAnchor.constraint(equalToConstant: 1),
                line.widthAnchor.constraint(equalTo: target.widthAnchor, constant: -2 * Self.rowInset),
            ])
        }
        target.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: target.widthAnchor).isActive = true
    }

    /// A button under the cards, at their right edge.
    func footer(_ button: NSButton) {
        separator()
        let line = NSStackView(views: [NSView(), button])
        page.addArrangedSubview(line)
        line.widthAnchor.constraint(equalToConstant: Self.cardWidth).isActive = true
    }

    /// The form with the window's padding, ready to be a tab's content.
    func makeContentView() -> NSView {
        let container = NSView()
        container.addSubview(page)
        NSLayoutConstraint.activate([
            page.topAnchor.constraint(equalTo: container.topAnchor, constant: 20),
            page.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Self.contentInset),
            container.bottomAnchor.constraint(greaterThanOrEqualTo: page.bottomAnchor, constant: 22),
            container.widthAnchor.constraint(equalToConstant: Self.contentWidth),
        ])
        return container
    }

    // MARK: - Controls

    static func note(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: 13)
        field.textColor = .secondaryLabelColor
        return field
    }

    static func segments(_ labels: [String], target: AnyObject, action: Selector) -> NSSegmentedControl {
        NSSegmentedControl(labels: labels, trackingMode: .selectOne, target: target, action: action)
    }

    static func popUp(_ titles: [String], target: AnyObject, action: Selector) -> NSPopUpButton {
        let popUp = NSPopUpButton(frame: .zero, pullsDown: false)
        popUp.addItems(withTitles: titles)
        popUp.target = target
        popUp.action = action
        popUp.font = .systemFont(ofSize: 13)
        return popUp
    }

    static func push(_ title: String, target: AnyObject, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: target, action: action)
        button.bezelStyle = .rounded
        button.font = .systemFont(ofSize: 13)
        return button
    }

    /// Truncates in the middle: both ends of a path matter.
    static func pathField(_ path: String) -> NSTextField {
        let field = NSTextField(labelWithString: path)
        field.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        field.textColor = .secondaryLabelColor
        field.lineBreakMode = .byTruncatingMiddle
        field.drawsBackground = true
        field.backgroundColor = .textBackgroundColor
        field.isBordered = true
        field.bezelStyle = .roundedBezel
        field.isBezeled = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }
}

/// A rounded group of rows, a step lighter or darker than the window behind it.
final class CardView: NSStackView {
    init() {
        super.init(frame: .zero)
        orientation = .vertical
        spacing = 0
        alignment = .centerX
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.045).cgColor
    }
}

private final class HairlineView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.4 : 0.09).setFill()
        bounds.fill()
    }
}

/// A switch in Pane's accent. `NSSwitch` takes its colour from System Settings and has no other.
final class AccentSwitch: NSButton {
    /// Set by the window from settings; a change redraws whatever is on screen.
    static var accent = NSColor.controlAccentColor

    private let onChange: (Bool) -> Void

    var isOn: Bool {
        get { state == .on }
        set { state = newValue ? .on : .off; needsDisplay = true }
    }

    init(onChange: @escaping (Bool) -> Void) {
        self.onChange = onChange
        super.init(frame: .zero)
        setButtonType(.toggle)
        isBordered = false
        title = ""
        target = self
        action = #selector(changed)
        setAccessibilityRole(.checkBox)
        setAccessibilitySubrole(.switch)
        widthAnchor.constraint(equalToConstant: 32).isActive = true
        heightAnchor.constraint(equalToConstant: 19).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func changed() {
        needsDisplay = true
        onChange(isOn)
    }

    override func accessibilityValue() -> Any? { isOn ? 1 : 0 }

    private var track: NSBezierPath {
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2)
    }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { track.fill() }

    override func draw(_ dirtyRect: NSRect) {
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        // The look follows a press before it is let go, so `state` alone is not it.
        let fill = isOn ? Self.accent : NSColor.labelColor.withAlphaComponent(contrast ? 0.35 : 0.16)
        fill.withAlphaComponent(fill.alphaComponent * (isEnabled ? 1 : 0.4)).setFill()
        track.fill()
        if isHighlighted {
            NSColor.black.withAlphaComponent(0.12).setFill()
            track.fill()
        }
        if contrast {
            NSColor.labelColor.withAlphaComponent(0.7).setStroke()
            let edge = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: bounds.height / 2, yRadius: bounds.height / 2)
            edge.stroke()
        }
        let side = bounds.height - 4
        NSColor.white.withAlphaComponent(isEnabled ? 1 : 0.6).setFill()
        NSBezierPath(ovalIn: NSRect(x: isOn ? bounds.width - side - 2 : 2, y: 2, width: side, height: side)).fill()
    }
}
