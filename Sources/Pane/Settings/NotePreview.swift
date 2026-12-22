import AppKit

/// Where the page put each piece of its sample note, and in what colour (258, `preview-style.ts`).
struct NotePreviewStyle: Decodable {
    struct Text: Decodable {
        let text: String
        let x, y, size, weight, kern: CGFloat
        let italic, strike: Bool
        let families: [String]
        let color: [CGFloat]
    }
    struct Shape: Decodable {
        let x, y, w, h, radius, line: CGFloat
        let color: [CGFloat]
    }
    let background: [CGFloat]
    let texts: [Text]
    let shapes: [Shape]
}

/// The note at the top of Appearance. Drawn here from the page's own numbers, so no second web view.
final class NotePreview: NSView {
    static let height: CGFloat = 148
    static let inset: CGFloat = 16

    /// Asks the page how the sample looks now. Nothing is drawn until it answers.
    var ask: ((CGFloat, @escaping (NotePreviewStyle?) -> Void) -> Void)?
    private var style: NotePreviewStyle? { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.height) }

    init() {
        super.init(frame: .zero)
        clipsToBounds = true
        heightAnchor.constraint(equalToConstant: Self.height).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Sample note")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    func reload() {
        ask?(SettingsForm.cardWidth - 2 * Self.inset) { [weak self] in self?.style = $0 }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        reload()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let style else { return }
        // The pane is translucent; what stands behind it here is a middling desktop.
        let ground = Self.colour(style.background)
        let isDark = ground.usingColorSpace(.sRGB).map { $0.redComponent < 0.5 } ?? false
        NSColor(white: isDark ? 0.36 : 0.93, alpha: 1).setFill()
        bounds.fill()
        ground.setFill()
        bounds.fill(using: .sourceOver)

        let bottom = max(
            style.shapes.map { $0.y + $0.h }.max() ?? 0,
            style.texts.map { $0.y + $0.size * 1.2 }.max() ?? 0
        )
        // In the middle while it fits; from the top, cut off below, when the text is large.
        let origin = NSPoint(x: Self.inset, y: max(12, (bounds.height - bottom) / 2))

        for shape in style.shapes {
            var rect = NSRect(x: origin.x + shape.x, y: origin.y + shape.y, width: shape.w, height: shape.h)
            Self.colour(shape.color).set()
            if shape.line > 0 { rect = rect.insetBy(dx: shape.line / 2, dy: shape.line / 2) }
            let radius = min(shape.radius, rect.width / 2, rect.height / 2)
            let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            path.lineWidth = shape.line
            if shape.line > 0 { path.stroke() } else { path.fill() }
        }
        for text in style.texts {
            (text.text as NSString).draw(at: NSPoint(x: origin.x + text.x, y: origin.y + text.y), withAttributes: [
                .font: Self.font(text),
                .foregroundColor: Self.colour(text.color),
                .kern: text.kern,
                .strikethroughStyle: text.strike ? NSUnderlineStyle.single.rawValue : 0,
            ])
        }
    }

    private static func colour(_ parts: [CGFloat]) -> NSColor {
        guard parts.count == 4 else { return .labelColor }
        return NSColor(srgbRed: parts[0], green: parts[1], blue: parts[2], alpha: parts[3])
    }

    /// The first family in the page's list that this Mac has, as WebKit chooses.
    private static func font(_ text: NotePreviewStyle.Text) -> NSFont {
        let weights: [(CGFloat, NSFont.Weight)] = [(350, .light), (450, .regular), (550, .medium), (650, .semibold), (750, .bold)]
        let weight = weights.first { text.weight < $0.0 }?.1 ?? .heavy
        let system = NSFont.systemFont(ofSize: text.size, weight: weight)
        func design(_ design: NSFontDescriptor.SystemDesign) -> NSFont {
            system.fontDescriptor.withDesign(design).flatMap { NSFont(descriptor: $0, size: text.size) } ?? system
        }
        var font = system
        search: for family in text.families {
            switch family.lowercased() {
            case "-apple-system", "system-ui", "blinkmacsystemfont", "sans-serif", "ui-sans-serif": break search
            case "ui-serif": font = design(.serif); break search
            case "ui-monospace": font = design(.monospaced); break search
            case "ui-rounded": font = design(.rounded); break search
            default:
                let named = family.lowercased() == "serif" ? "Times" : family.lowercased() == "monospace" ? "Courier" : family
                guard NSFontManager.shared.availableMembers(ofFontFamily: named) != nil else { continue }
                font = NSFontManager.shared.font(withFamily: named, traits: text.weight >= 600 ? .boldFontMask : [], weight: 5, size: text.size) ?? system
                break search
            }
        }
        return text.italic ? NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) : font
    }
}
