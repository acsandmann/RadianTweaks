// The list below a login field. It's a window of its own: a page can't read it, cover it, or make it invisible to get
// clicks on it. It never takes the keyboard, so the page keeps its cursor and passes on the keys for the list.
import AppKit

struct Suggestion {
    var symbol: String? = "key.fill"
    var title: String
    var detail = ""
    var isCode = false  // a password, to read letter by letter
    var startsGroup = false
    /// Nil for one that only says something.
    var choose: (() -> Void)?
}

private final class SuggestionPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

private final class SuggestionRow: NSView {
    static func height(of suggestion: Suggestion) -> CGFloat { suggestion.detail.isEmpty ? 32 : 46 }
    private static let textX: CGFloat = 32

    let suggestion: Suggestion
    var onHover: (() -> Void)?
    var isActive = false {
        didSet { if isActive != oldValue { needsDisplay = true } }
    }
    private(set) var idealWidth: CGFloat = 0

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    init(_ suggestion: Suggestion, width: CGFloat) {
        self.suggestion = suggestion
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.height(of: suggestion)))
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous

        let title = NSTextField(labelWithString: suggestion.title)
        title.font = .systemFont(ofSize: 13, weight: suggestion.detail.isEmpty ? .regular : .medium)
        if suggestion.choose == nil { title.textColor = .secondaryLabelColor }
        let detail = suggestion.detail.isEmpty ? nil : NSTextField(labelWithString: suggestion.detail)
        detail?.font = suggestion.isCode ? .monospacedSystemFont(ofSize: 11.5, weight: .regular) : .systemFont(ofSize: 11.5)
        detail?.textColor = .secondaryLabelColor

        let x = suggestion.symbol == nil ? 10 : Self.textX
        var y = detail == nil ? 8 : 6 as CGFloat
        for label in [title, detail].compactMap({ $0 }) {
            label.lineBreakMode = .byTruncatingTail
            let size = label.fittingSize
            idealWidth = max(idealWidth, ceil(size.width) + x + 12)
            label.frame = NSRect(x: x, y: y, width: width - x - 10, height: ceil(size.height))
            label.autoresizingMask = .width
            y = label.frame.maxY + 1
            addSubview(label)
        }
        if let symbol = suggestion.symbol, let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 12, weight: .medium)) {
            let icon = NSImageView(image: image)
            icon.contentTintColor = .secondaryLabelColor
            icon.frame = NSRect(x: 8, y: 0, width: 18, height: frame.height)
            addSubview(icon)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(suggestion.choose == nil ? .staticText : .button)
        setAccessibilityLabel(suggestion.isCode ? suggestion.title : [suggestion.title, suggestion.detail].filter { !$0.isEmpty }.joined(separator: ", "))
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { nil }

    override func updateLayer() {
        layer?.backgroundColor = isActive ? NSColor.controlAccentColor.withAlphaComponent(0.22).cgColor : nil
    }

    // The labels on it aren't for clicking.
    override func hitTest(_ point: NSPoint) -> NSView? { NSPointInRect(point, frame) ? self : nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { if suggestion.choose != nil { onHover?() } }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if NSPointInRect(convert(event.locationInWindow, from: nil), bounds) { suggestion.choose?() }
    }
    override func accessibilityPerformPress() -> Bool { suggestion.choose?(); return suggestion.choose != nil }
}

final class SuggestionList {
    private static let padding: CGFloat = 4, groupGap: CGFloat = 9, gap: CGFloat = 4, mostHeight: CGFloat = 240
    private static let widths: ClosedRange<CGFloat> = 224...380

    private var panel: SuggestionPanel?
    private var scroll: NSScrollView?
    private var rows: [SuggestionRow] = []
    private(set) var active = -1

    var isShown: Bool { panel?.isVisible == true }
    /// The window it belongs to, while it's shown.
    var window: NSWindow? { isShown ? panel?.parent : nil }
    var hasActive: Bool { rows.indices.contains(active) }

    /// Below a field, or above it if there's more room. The field's place is on the screen.
    func show(_ suggestions: [Suggestion], at field: NSRect, in window: NSWindow, selectsFirst: Bool) {
        let list = FlippedView()
        let made = suggestions.map { SuggestionRow($0, width: Self.widths.upperBound) }
        let widest = max(field.width, made.map(\.idealWidth).max() ?? 0) + Self.padding * 2
        let width = min(max(widest, Self.widths.lowerBound), Self.widths.upperBound)
        var y = Self.padding
        for (index, row) in made.enumerated() {
            if row.suggestion.startsGroup, index > 0 {
                let line = NSBox(frame: NSRect(x: 10, y: y + (Self.groupGap - 1) / 2, width: width - 20, height: 1))
                line.boxType = .separator
                list.addSubview(line)
                y += Self.groupGap
            }
            row.frame = NSRect(x: Self.padding, y: y, width: width - Self.padding * 2, height: row.frame.height)
            row.onHover = { [weak self] in self?.activate(index) }
            list.addSubview(row)
            y = row.frame.maxY
        }
        let full = y + Self.padding
        list.frame = NSRect(x: 0, y: 0, width: width, height: full)

        let room = (window.screen ?? NSScreen.main)?.visibleFrame ?? window.frame
        let below = field.minY - Self.gap - room.minY, above = room.maxY - field.maxY - Self.gap
        let wanted = min(full, Self.mostHeight), isBelow = below >= wanted || below >= above
        let height = min(wanted, max(isBelow ? below : above, 0))
        let x = min(max(field.minX, room.minX), room.maxX - width)
        let frame = NSRect(x: round(x), y: round(isBelow ? field.minY - Self.gap - height : field.maxY + Self.gap), width: width, height: height)

        let panel = self.panel ?? makePanel()
        self.panel = panel
        let isDark = window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        panel.appearance = window.effectiveAppearance
        panel.level = window.level
        // Without it a white page shines through a dark list, and its text is hard to read.
        scroll?.layer?.backgroundColor = NSColor(white: isDark ? 0.13 : 1, alpha: 0.65).cgColor
        panel.contentView?.layer?.borderColor = NSColor(white: isDark ? 1 : 0, alpha: isDark ? 0.18 : 0.12).cgColor
        panel.setFrame(frame, display: false)
        scroll?.hasVerticalScroller = full > height
        scroll?.documentView = list
        rows = made
        active = selectsFirst && suggestions.first?.choose != nil ? 0 : -1
        for (index, row) in made.enumerated() { row.isActive = index == active }
        if panel.parent !== window {
            panel.parent?.removeChildWindow(panel)
            window.addChildWindow(panel, ordered: .above)
        }
        panel.orderFront(nil)
        panel.invalidateShadow()
    }

    func hide() {
        guard let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        scroll?.documentView = nil  // it can have passwords in it
        rows = []
        active = -1
    }

    /// Up or down, past the ones that can't be chosen.
    func move(by step: Int) {
        var next = active < 0 && step < 0 ? rows.count : active
        for _ in rows {
            next = (next + step + rows.count) % rows.count
            guard rows[next].suggestion.choose != nil else { continue }
            activate(next)
            rows[next].scrollToVisible(rows[next].bounds.insetBy(dx: 0, dy: -Self.padding))
            return
        }
    }

    func chooseActive() { if hasActive { rows[active].suggestion.choose?() } }

    private func activate(_ index: Int) {
        if hasActive { rows[active].isActive = false }
        active = index
        if hasActive { rows[active].isActive = true }
    }

    private func makePanel() -> SuggestionPanel {
        let panel = SuggestionPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        let back = NSVisualEffectView()
        back.material = .popover
        back.blendingMode = .behindWindow
        back.state = .active
        back.wantsLayer = true
        back.layer?.cornerRadius = 13
        back.layer?.cornerCurve = .continuous
        back.layer?.masksToBounds = true
        back.layer?.borderWidth = 0.5
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.wantsLayer = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.autoresizingMask = [.width, .height]
        back.addSubview(scroll)
        panel.contentView = back
        scroll.frame = back.bounds
        self.scroll = scroll
        return panel
    }
}
