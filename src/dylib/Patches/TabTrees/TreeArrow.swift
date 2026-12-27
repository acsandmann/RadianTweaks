// The arrow in front of a tab that has others in its tree. It opens and closes the tree.
import AppKit

final class TreeArrow: NSView {
    /// Its middle, from the left of the tab's icon.
    static let width: CGFloat = 20

    var toggle: (_ all: Bool) -> Void = { _ in }
    private(set) var isClosed = false
    private let shape = CAShapeLayer()
    private var isHovered = false { didSet { if isHovered != oldValue { color() } } }
    private var isPressed = false { didSet { if isPressed != oldValue { color() } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        // The same lines as the arrow of a folder, pointing down.
        let path = CGMutablePath()
        path.move(to: CGPoint(x: -3.5, y: -1.75))
        path.addLine(to: CGPoint(x: 0, y: 1.75))
        path.addLine(to: CGPoint(x: 3.5, y: -1.75))
        shape.path = path
        shape.fillColor = nil
        shape.lineWidth = 1.5
        shape.lineCap = .round
        shape.lineJoin = .round
        shape.actions = ["position": NSNull(), "transform": NSNull(), "bounds": NSNull()]
        layer?.addSublayer(shape)
        color()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        shape.position = CGPoint(x: bounds.midX, y: bounds.midY)
        shape.contentsScale = window?.backingScaleFactor ?? 2
    }

    func set(closed: Bool, animated: Bool) {
        guard isClosed != closed else { return }
        isClosed = closed
        let angle: CGFloat = closed ? -.pi / 2 : 0
        if animated {
            let turn = CASpringAnimation(keyPath: "transform.rotation.z")
            (turn.stiffness, turn.damping, turn.duration) = (1093.58, 66.14, 0.3)
            turn.fromValue = shape.presentation()?.value(forKeyPath: "transform.rotation.z") ?? (closed ? 0 : -CGFloat.pi / 2)
            turn.toValue = angle
            shape.add(turn, forKey: "turn")
        }
        shape.transform = CATransform3DMakeRotation(angle, 0, 0, 1)
    }

    func appear() {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.duration = 0.2
        layer?.add(fade, forKey: "appear")
    }

    private func color() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        shape.strokeColor = NSColor(white: dark ? 1 : 0, alpha: isPressed ? 0.95 : isHovered ? 0.8 : 0.45).cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        color()
    }

    // MARK: Pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) { isPressed = true }
    override func mouseDragged(with event: NSEvent) { isPressed = isInside(event) }
    override func mouseUp(with event: NSEvent) {
        isPressed = false
        if isInside(event) { toggle(event.modifierFlags.contains(.option)) }
    }

    private func isInside(_ event: NSEvent) -> Bool { bounds.contains(convert(event.locationInWindow, from: nil)) }

    // MARK: VoiceOver

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .disclosureTriangle }
    override func accessibilityLabel() -> String? { isClosed ? "Show tabs in tree" : "Hide tabs in tree" }
    override func accessibilityValue() -> Any? { isClosed ? 0 : 1 }
    override func accessibilityPerformPress() -> Bool {
        toggle(false)
        return true
    }
}
