// Native macOS Liquid-Glass floating panel for unlocking Apple Passwords with the 6-digit PIN
// and for picking saved logins via the Edit menu or keyboard shortcut.
import AppKit
import QuartzCore

private final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// 6-digit code entry view with individual visual digit boxes, paste support, and auto-submit.
private final class PinCodeView: NSView, NSTextInputClient {
    var onComplete: ((String) -> Void)?
    var onCancel: (() -> Void)?
    var isEnabled = true {
        didSet { needsDisplay = true }
    }

    private(set) var digits: String = "" {
        didSet {
            needsDisplay = true
            if digits.count == 6 {
                let code = digits
                onComplete?(code)
            }
        }
    }

    override var acceptsFirstResponder: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 268, height: 48) }

    func clear() {
        digits = ""
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {  // Escape
            onCancel?()
            return
        }
        guard isEnabled else { return }
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "v" {
            paste(nil)
            return
        }
        if event.keyCode == 51 || event.keyCode == 117 {  // Backspace / Delete
            if !digits.isEmpty { digits.removeLast() }
            return
        }
        if let chars = event.characters {
            appendDigits(from: chars)
        }
    }

    @objc func paste(_ sender: Any?) {
        guard isEnabled, let text = NSPasteboard.general.string(forType: .string) else { return }
        let clean = String(text.filter(\.isNumber).prefix(6))
        if !clean.isEmpty { digits = clean }
    }

    private func appendDigits(from text: String) {
        let numbers = text.filter(\.isNumber)
        guard !numbers.isEmpty else { return }
        let room = max(0, 6 - digits.count)
        guard room > 0 else { return }
        digits.append(contentsOf: numbers.prefix(room))
    }

    override func draw(_ dirtyRect: NSRect) {
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let boxWidth: CGFloat = 38
        let gap: CGFloat = 8
        let boxHeight = bounds.height - 4
        let total = boxWidth * 6 + gap * 5
        let startX = floor((bounds.width - total) / 2)
        let y: CGFloat = 2
        let focused = window?.firstResponder === self && isEnabled
        let activeIndex = min(digits.count, 5)
        let chars = Array(digits)

        let font = NSFont.monospacedDigitSystemFont(ofSize: 22, weight: .semibold)
        let textColor = isEnabled ? NSColor.labelColor : NSColor.tertiaryLabelColor
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: textColor]

        for i in 0..<6 {
            let rect = NSRect(x: startX + CGFloat(i) * (boxWidth + gap), y: y, width: boxWidth, height: boxHeight)
            let path = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
            let fill = isDark ? NSColor(white: 1, alpha: 0.08) : NSColor(white: 0, alpha: 0.05)
            fill.setFill()
            path.fill()

            let isActive = focused && i == activeIndex && digits.count < 6
            let strokeColor: NSColor
            if isActive {
                strokeColor = NSColor.controlAccentColor
            } else {
                strokeColor = isDark ? NSColor(white: 1, alpha: 0.16) : NSColor(white: 0, alpha: 0.14)
            }
            strokeColor.setStroke()
            path.lineWidth = isActive ? 2.0 : 1.0
            path.stroke()

            if i < chars.count {
                let s = String(chars[i]) as NSString
                let size = s.size(withAttributes: attrs)
                s.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attrs)
            }
        }
    }

    // Minimal NSTextInputClient conformance so macOS input / AutoFill doesn't complain.
    func insertText(_ string: Any, replacementRange: NSRange) {
        guard isEnabled else { return }
        if let str = string as? String { appendDigits(from: str) }
        else if let attr = string as? NSAttributedString { appendDigits(from: attr.string) }
    }
    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {}
    func unmarkText() {}
    func selectedRange() -> NSRange { NSRange(location: digits.count, length: 0) }
    func markedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
    func hasMarkedText() -> Bool { false }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect { .zero }
    func characterIndex(for point: NSPoint) -> Int { 0 }
}

/// Interactive row button used inside the Quick Accounts Picker.
private final class PickerRowButton: NSButton {
    private var isHovered = false { didSet { needsDisplay = true } }
    override var acceptsFirstResponder: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func draw(_ dirtyRect: NSRect) {
        if isHovered || isHighlighted {
            let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let bg = NSColor.controlAccentColor.withAlphaComponent(isHighlighted ? 0.28 : (isDark ? 0.22 : 0.14))
            bg.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        }
        // Room for the background around the icon.
        NSGraphicsContext.current?.cgContext.translateBy(x: 7, y: 0)
        super.draw(dirtyRect)
    }
}

final class PasswordsPanelController: NSObject, NSWindowDelegate {
    private var panel: FloatingPanel?
    private var pinView: PinCodeView?
    private var statusLabel: NSTextField?
    private var spinner: NSProgressIndicator?
    private var newCodeButton: NSButton?
    private var keepsKeyboardUntil = Date.distantPast
    private var onRequestNewCode: (() -> Void)?
    private var onSubmitPin: ((String) -> Void)?
    private var clickOutsideMonitor: Any?
    private var onClose: (() -> Void)?

    var isUnlocking: Bool { pinView != nil && panel?.isVisible == true }

    func focus() {
        NSApp.activate(ignoringOtherApps: true)
        panel?.makeKeyAndOrderFront(nil)
        if let pinView { panel?.makeFirstResponder(pinView) }
    }

    /// macOS shows its code in a window of its own, which takes the keyboard just after. The code is typed here, so take
    /// it back, unless someone went to another app.
    func windowDidResignKey(_ notification: Notification) {
        guard isUnlocking, Date() < keepsKeyboardUntil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, self.isUnlocking, !NSApp.isActive, NSWorkspace.shared.frontmostApplication?.activationPolicy != .regular else { return }
            self.focus()
        }
    }

    func close() {
        removeOutsideMonitor()
        panel?.orderOut(nil)
        panel = nil
        pinView = nil
        statusLabel = nil
        spinner = nil
        newCodeButton = nil
        let closed = onClose
        onClose = nil
        closed?()
    }

    func showUnlock(connecting: Bool,
                    onSubmitPin: @escaping (String) -> Void,
                    onRequestNewCode: @escaping () -> Void,
                    onCancel: @escaping () -> Void) {
        self.onSubmitPin = onSubmitPin
        self.onRequestNewCode = onRequestNewCode

        let width: CGFloat = 332
        let height: CGFloat = 216
        let (panel, content) = makePanel(size: NSSize(width: width, height: height))

        let icon = NSImageView(frame: NSRect(x: width / 2 - 18, y: height - 50, width: 36, height: 36))
        if let sym = NSImage(systemSymbolName: "key.fill", accessibilityDescription: "Apple Passwords") {
            let config = NSImage.SymbolConfiguration(pointSize: 18, weight: .semibold)
            icon.image = sym.withSymbolConfiguration(config)
        }
        icon.contentTintColor = .white
        icon.wantsLayer = true
        icon.layer?.backgroundColor = NSColor.systemGreen.cgColor
        icon.layer?.cornerRadius = 10
        icon.layer?.cornerCurve = .continuous
        content.addSubview(icon)

        let title = NSTextField(labelWithString: "Unlock Apple Passwords")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.alignment = .center
        title.frame = NSRect(x: 20, y: height - 78, width: width - 40, height: 20)
        content.addSubview(title)

        let status = NSTextField(wrappingLabelWithString: connecting ? "Connecting to Apple Passwords…" : "Enter the 6-digit code shown on your Mac.")
        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        status.alignment = .center
        status.frame = NSRect(x: 20, y: height - 110, width: width - 40, height: 28)
        content.addSubview(status)
        self.statusLabel = status

        let pin = PinCodeView(frame: NSRect(x: (width - 268) / 2, y: 54, width: 268, height: 48))
        pin.isEnabled = !connecting
        pin.onComplete = { [weak self] code in self?.onSubmitPin?(code) }
        pin.onCancel = { [weak self] in self?.close() }
        content.addSubview(pin)
        self.pinView = pin

        let spin = NSProgressIndicator(frame: NSRect(x: width / 2 - 8, y: 70, width: 16, height: 16))
        spin.style = .spinning
        spin.controlSize = .small
        spin.isDisplayedWhenStopped = false
        if connecting { spin.startAnimation(nil) }
        content.addSubview(spin)
        self.spinner = spin

        let newCode = NSButton(title: "New Code", target: self, action: #selector(requestNewCodeTapped))
        newCode.bezelStyle = .rounded
        newCode.controlSize = .small
        newCode.isEnabled = !connecting
        newCode.frame = NSRect(x: 20, y: 16, width: 88, height: 24)
        content.addSubview(newCode)
        self.newCodeButton = newCode

        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelTapped))
        cancel.bezelStyle = .rounded
        cancel.controlSize = .small
        cancel.keyEquivalent = "\u{1b}"
        cancel.frame = NSRect(x: width - 92, y: 16, width: 72, height: 24)
        content.addSubview(cancel)

        onClose = onCancel
        present(panel)
        if !connecting { panel.makeFirstResponder(pin) }
    }

    func setUnlockConnecting(_ message: String) {
        statusLabel?.stringValue = message
        statusLabel?.textColor = .secondaryLabelColor
        pinView?.isEnabled = false
        newCodeButton?.isEnabled = false
        spinner?.startAnimation(nil)
    }

    func setUnlockReady(_ message: String = "Enter the 6-digit code shown on your Mac.") {
        statusLabel?.stringValue = message
        statusLabel?.textColor = .secondaryLabelColor
        spinner?.stopAnimation(nil)
        pinView?.clear()
        pinView?.isEnabled = true
        newCodeButton?.isEnabled = true
        if let pin = pinView { panel?.makeFirstResponder(pin) }
        keepsKeyboardUntil = Date().addingTimeInterval(2.5)
    }

    func setUnlockError(_ message: String, allowRetry: Bool) {
        statusLabel?.stringValue = message
        statusLabel?.textColor = .systemRed
        spinner?.stopAnimation(nil)
        pinView?.clear()
        pinView?.isEnabled = allowRetry
        newCodeButton?.isEnabled = true
        if let pin = pinView {
            shake(pin)
            if allowRetry { panel?.makeFirstResponder(pin) }
        }
    }

    func finishUnlockSuccess() {
        onClose = nil
        close()
    }

    /// Shows the Quick Accounts Picker for the active tab.
    func showAccounts(host: String,
                      logins: [SavedLogin],
                      onSelect: @escaping (SavedLogin) -> Void,
                      onRefresh: @escaping () -> Void,
                      onLock: @escaping () -> Void) {
        let rowHeight: CGFloat = 34
        let shownLogins = Array(logins.prefix(6))
        let listHeight = shownLogins.isEmpty ? 38 : CGFloat(shownLogins.count) * rowHeight + 4
        let width: CGFloat = 304
        let height: CGFloat = 54 + listHeight + 44
        let (panel, content) = makePanel(size: NSSize(width: width, height: height))

        let header = NSTextField(labelWithString: host.isEmpty ? "Apple Passwords" : host)
        header.font = .systemFont(ofSize: 13, weight: .semibold)
        header.lineBreakMode = .byTruncatingMiddle
        header.frame = NSRect(x: 16, y: height - 32, width: width - 32, height: 18)
        content.addSubview(header)

        let sepTop = NSBox(frame: NSRect(x: 12, y: height - 42, width: width - 24, height: 1))
        sepTop.boxType = .separator
        content.addSubview(sepTop)

        var y = height - 48
        if shownLogins.isEmpty {
            let empty = NSTextField(labelWithString: "No saved passwords for this site.")
            empty.font = .systemFont(ofSize: 12)
            empty.textColor = .secondaryLabelColor
            empty.alignment = .center
            empty.frame = NSRect(x: 16, y: y - 28, width: width - 32, height: 18)
            content.addSubview(empty)
        } else {
            for login in shownLogins {
                y -= rowHeight
                let button = PickerRowButton(frame: NSRect(x: 10, y: y, width: width - 20, height: rowHeight - 2))
                button.isBordered = false
                button.alignment = .left
                button.contentTintColor = .labelColor
                button.title = "  " + (login.username.isEmpty ? "(no username)" : login.username)
                button.font = .systemFont(ofSize: 13)
                if let sym = NSImage(systemSymbolName: "key.fill", accessibilityDescription: nil) {
                    button.image = sym.withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
                    button.imagePosition = .imageLeading
                }
                button.target = self
                button.action = #selector(accountRowTapped(_:))
                objc_setAssociatedObject(button, &Self.rowActionKey, { [weak self] in
                    self?.close()
                    onSelect(login)
                } as () -> Void, .OBJC_ASSOCIATION_COPY_NONATOMIC)
                content.addSubview(button)
            }
        }

        let sepBottom = NSBox(frame: NSRect(x: 12, y: 40, width: width - 24, height: 1))
        sepBottom.boxType = .separator
        content.addSubview(sepBottom)

        let refresh = NSButton(title: "Refresh", target: self, action: #selector(closureButtonTapped(_:)))
        refresh.bezelStyle = .rounded
        refresh.controlSize = .small
        refresh.frame = NSRect(x: 14, y: 10, width: 74, height: 22)
        objc_setAssociatedObject(refresh, &Self.rowActionKey, onRefresh, .OBJC_ASSOCIATION_COPY_NONATOMIC)
        content.addSubview(refresh)

        let lock = NSButton(title: "Lock", target: self, action: #selector(closureButtonTapped(_:)))
        lock.bezelStyle = .rounded
        lock.controlSize = .small
        lock.frame = NSRect(x: width - 74, y: 10, width: 60, height: 22)
        objc_setAssociatedObject(lock, &Self.rowActionKey, { [weak self] in
            self?.close()
            onLock()
        } as () -> Void, .OBJC_ASSOCIATION_COPY_NONATOMIC)
        content.addSubview(lock)

        present(panel)
        installOutsideMonitor()
    }

    /// Asks which account a new password is for. Closing it counts as another one, so the password still gets saved.
    func showChoice(title: String, usernames: [String], chosen: @escaping (String) -> Void) {
        let rowHeight: CGFloat = 34, width: CGFloat = 304, most = 7
        let rows = usernames.map { ($0, "key.fill") } + [("Another Account", "plus")]
        let listHeight = CGFloat(rows.count) * rowHeight, shown = min(listHeight, CGFloat(most) * rowHeight + rowHeight / 2)
        let (panel, content) = makePanel(size: NSSize(width: width, height: shown + 72))

        let header = NSTextField(wrappingLabelWithString: title)
        header.font = .systemFont(ofSize: 13, weight: .semibold)
        header.frame = NSRect(x: 16, y: shown + 18, width: width - 32, height: 38)
        content.addSubview(header)

        let list = NSView(frame: NSRect(x: 0, y: 0, width: width, height: listHeight))
        for (i, row) in rows.enumerated() {
            let button = PickerRowButton(frame: NSRect(x: 10, y: listHeight - CGFloat(i + 1) * rowHeight, width: width - 20, height: rowHeight - 2))
            button.isBordered = false
            button.alignment = .left
            button.contentTintColor = .labelColor
            button.title = "  " + row.0
            button.font = .systemFont(ofSize: 13)
            button.lineBreakMode = .byTruncatingMiddle
            button.image = NSImage(systemSymbolName: row.1, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(accountRowTapped(_:))
            objc_setAssociatedObject(button, &Self.rowActionKey, { [weak self] in
                self?.onClose = nil
                self?.close()
                chosen(i < usernames.count ? usernames[i] : "")
            } as () -> Void, .OBJC_ASSOCIATION_COPY_NONATOMIC)
            list.addSubview(button)
        }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 8, width: width, height: shown))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = listHeight > shown
        scroll.documentView = list
        list.scroll(NSPoint(x: 0, y: listHeight - shown))
        content.addSubview(scroll)

        onClose = { chosen("") }
        present(panel)
        installOutsideMonitor()
    }

    private static var rowActionKey: UInt8 = 0

    @objc private func accountRowTapped(_ sender: NSButton) {
        (objc_getAssociatedObject(sender, &Self.rowActionKey) as? () -> Void)?()
    }

    @objc private func closureButtonTapped(_ sender: NSButton) {
        (objc_getAssociatedObject(sender, &Self.rowActionKey) as? () -> Void)?()
    }

    @objc private func requestNewCodeTapped() { onRequestNewCode?() }
    @objc private func cancelTapped() { close() }

    private func makePanel(size: NSSize) -> (FloatingPanel, NSView) {
        close()
        let panel = FloatingPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.isMovableByWindowBackground = true
        panel.delegate = self

        let visual = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        visual.material = .popover
        visual.blendingMode = .behindWindow
        visual.state = .active
        visual.wantsLayer = true
        visual.layer?.cornerRadius = 16
        visual.layer?.cornerCurve = .continuous
        visual.layer?.masksToBounds = true
        let isDark = (NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        visual.layer?.borderWidth = 0.5
        visual.layer?.borderColor = NSColor(white: isDark ? 1 : 0, alpha: isDark ? 0.18 : 0.12).cgColor
        panel.contentView = visual
        self.panel = panel
        return (panel, visual)
    }

    private func present(_ panel: FloatingPanel) {
        if let parent = NSApp.keyWindow ?? NSApp.mainWindow {
            let f = parent.frame
            let origin = NSPoint(x: f.midX - panel.frame.width / 2, y: f.maxY - panel.frame.height - 96)
            panel.setFrameOrigin(origin)
        } else {
            panel.center()
        }
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func installOutsideMonitor() {
        removeOutsideMonitor()
        clickOutsideMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self, let panel = self.panel, panel.isVisible else { return event }
            if event.type == .keyDown && event.keyCode == 53 {
                self.close()
                return nil
            }
            if (event.type == .leftMouseDown || event.type == .rightMouseDown) && event.window !== panel {
                self.close()
            }
            return event
        }
    }

    private func removeOutsideMonitor() {
        if let monitor = clickOutsideMonitor {
            NSEvent.removeMonitor(monitor)
            clickOutsideMonitor = nil
        }
    }

    private func shake(_ view: NSView) {
        view.wantsLayer = true
        let anim = CAKeyframeAnimation(keyPath: "transform.translation.x")
        anim.values = [0, -8, 8, -6, 6, -3, 3, 0]
        anim.duration = 0.34
        view.layer?.add(anim, forKey: "shake")
    }
}
