// Coordinates the Apple Passwords client, isolated page script messages, native unlock panel, and Edit menu item.
import AppKit

/// A field someone is in, that a page wants a list for.
private final class Offer {
    let page: RTWebPage
    let number: Int
    let isCode: Bool
    /// Whether the field says what it's for. If not, it only gets a list when there's something in it.
    let isSure: Bool
    /// New passwords, by name.
    let suggested: [(label: String, value: String)]
    let wantsOnlyNew: Bool
    let hasPasswordField: Bool
    // In the frame, in CSS pixels, and how many pixels of the screen one of those is.
    var rect = NSRect.zero, ratio: CGFloat = 1

    var typed = ""
    var url = ""
    var isLocked = false
    var logins: [SavedLogin] = []
    var codes: [SavedCode] = []

    init?(page: RTWebPage, message: [String: Any]) {
        guard let number = message["number"] as? Int else { return nil }
        self.page = page
        self.number = number
        isCode = message["isCode"] as? Bool ?? false
        isSure = message["isSure"] as? Bool ?? false
        suggested = (message["suggested"] as? [[String: String]] ?? []).compactMap { each in each["label"].flatMap { label in each["value"].map { (label, $0) } } }
        wantsOnlyNew = message["wantsOnlyNew"] as? Bool ?? false
        hasPasswordField = message["hasPasswordField"] as? Bool ?? false
        guard place(message) else { return nil }
    }

    /// False if the page's numbers make no sense.
    func place(_ message: [String: Any]) -> Bool {
        guard let sides = message["rect"] as? [Double], sides.count == 4, sides.allSatisfy({ abs($0) < 100_000 }),
              let ratio = message["ratio"] as? Double, (0.1...20).contains(ratio) else { return false }
        rect = NSRect(x: sides[0], y: sides[1], width: sides[2], height: sides[3])
        self.ratio = ratio
        return true
    }
}

@objc(RTApplePasswords) final class ApplePasswordsController: NSObject {
    private static let client = PasswordsClient { RTSupport("bin/apple-passwords") }
    private static let panel = PasswordsPanelController()
    private static let list = SuggestionList()
    private static var offer: Offer?
    /// macOS can ask for Touch ID for this one, which takes a while and the keyboard. No lists until then.
    private static var filling: Offer?
    private static var script: RTWebScript?
    private static var menuItem: NSMenuItem?
    private static weak var lastFocusedPage: RTWebPage?
    private static var isOn = false
    private static var observers: [Any] = []
    private static var scrollMonitor: Any?

    @objc static var isSupported: Bool {
        guard RTHasWebPages() else { return false }
        let appleHelper = "/System/Cryptexes/App/System/Library/CoreServices/PasswordManagerBrowserExtensionHelper.app/Contents/MacOS/PasswordManagerBrowserExtensionHelper"
        return FileManager.default.isExecutableFile(atPath: appleHelper)
            || FileManager.default.fileExists(atPath: "/Library/Google/Chrome/NativeMessagingHosts/com.apple.passwordmanager.json")
    }

    @objc static func install(scriptSource: String, onFailed: @escaping () -> Void) {
        guard script == nil else { return }
        client.onStateChange = { state in
            // While the panel is open it has the keyboard, and the page can't have a list yet.
            if state == .unlocked, !panel.isUnlocking { lastFocusedPage?.send("unlocked", detail: [:]) }
        }
        client.onNewCode = { lastFocusedPage?.send("again", detail: [:]) }
        client.chooseAccount = { host, usernames, chosen in
            panel.showChoice(title: "Which account on \(host) is this password for?", usernames: usernames, chosen: chosen)
        }
        script = RTInstallIsolatedScript(
            "RadianPasswords",
            scriptSource,
            { url, topURL, isTopFrame in
                PasswordsHelperLogic.isAllowedFrame(url: url, topURL: topURL, isTopFrame: isTopFrame)
            },
            { page, text in
                handle(page: page, text: text)
            },
            onFailed
        )
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in client.disconnect() },
            center.addObserver(forName: NSApplication.didFinishLaunchingNotification, object: nil, queue: .main) { _ in
                if isOn { installMenuItem() }
            },
        ] + [NSWindow.didResignKeyNotification, NSWindow.willBeginSheetNotification, NSWindow.willCloseNotification].map {
            center.addObserver(forName: $0, object: nil, queue: .main) { note in
                if let window = list.window, note.object as? NSWindow === window { closeList() }
            }
        }
    }

    @objc static var isTurnedOn: Bool { isOn }

    /// There's something new to suggest in a tab.
    @objc static func lookAgain(inTab tab: Int32) {
        if isOn, let page = lastFocusedPage, page.tabNumber == tab { page.send("again", detail: [:]) }
    }

    @objc static func turn(_ on: Bool) {
        isOn = on
        script?.on = on
        if on {
            installMenuItem()
        } else {
            removeMenuItem()
            closeList()
            filling = nil
            panel.close()
            client.disconnect()
            lastFocusedPage = nil
        }
    }

    // MARK: Menu item (Edit > Apple Passwords…)

    private static func installMenuItem() {
        guard menuItem == nil, let mainMenu = NSApp.mainMenu else { return }
        let editMenu = mainMenu.items.first { $0.title == "Edit" }?.submenu ?? mainMenu.items.dropFirst().first?.submenu
        guard let editMenu else { return }
        let item = NSMenuItem(title: "Apple Passwords…", action: #selector(openQuickPicker), keyEquivalent: "\\")
        item.keyEquivalentModifierMask = [.command, .shift]
        item.target = self
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(item)
        menuItem = item
    }

    private static func removeMenuItem() {
        guard let item = menuItem, let menu = item.menu else { return }
        let idx = menu.index(of: item)
        menu.removeItem(item)
        if idx > 0, idx - 1 < menu.items.count, menu.items[idx - 1].isSeparatorItem {
            menu.removeItem(at: idx - 1)
        }
        menuItem = nil
    }

    @objc private static func openQuickPicker() {
        guard isOn else { return }
        let page = lastFocusedPage ?? script?.activePage()
        if !client.isReady {
            beginUnlockFlow(for: page)
            return
        }
        guard let page else {
            panel.showAccounts(host: "", logins: [], onSelect: { _ in }, onRefresh: { client.clearCache() }, onLock: { client.disconnect() })
            return
        }
        page.findURL { rawURL in
            guard let url = rawURL, PasswordsHelperLogic.isSupportedCredentialURL(url), let host = PasswordsHelperLogic.host(of: url) else {
                DispatchQueue.main.async {
                    panel.showAccounts(host: "", logins: [], onSelect: { _ in }, onRefresh: { client.clearCache() }, onLock: { client.disconnect() })
                }
                return
            }
            client.getLoginNames(tabId: Int(page.tabNumber), url: url) { result in
                DispatchQueue.main.async {
                    switch result {
                    case .success(let logins):
                        panel.showAccounts(
                            host: host,
                            logins: logins,
                            onSelect: { login in fill(login: login.username, in: page, url: url) },
                            onRefresh: {
                                client.clearCache()
                                openQuickPicker()
                            },
                            onLock: { client.disconnect() }
                        )
                    case .failure(PasswordsClientError.notUnlocked):
                        beginUnlockFlow(for: page)
                    case .failure:
                        panel.showAccounts(host: host, logins: [], onSelect: { _ in }, onRefresh: { client.clearCache() }, onLock: { client.disconnect() })
                    }
                }
            }
        }
    }

    // MARK: Native Unlock UI Flow

    private static func beginUnlockFlow(for page: RTWebPage?, toSave: Bool = false) {
        let ready = toSave ? "Enter the 6-digit code to save your new password." : "Enter the 6-digit code shown on your Mac."
        if let page { lastFocusedPage = page }  // it hears about it once it's unlocked
        if panel.isUnlocking { return panel.focus() }
        let alreadyConnected = client.state == .needsPin
        panel.showUnlock(
            connecting: !alreadyConnected,
            onSubmitPin: { pin in
                panel.setUnlockConnecting("Verifying code…")
                client.verifyPin(pin) { result in
                    DispatchQueue.main.async {
                        switch result {
                        case .success:
                            panel.finishUnlockSuccess()
                            lastFocusedPage?.send("unlocked", detail: [:])
                        case .failure(PasswordsClientError.incorrectPin):
                            panel.setUnlockError("Incorrect code. Requesting a new one…", allowRetry: false)
                            client.requestChallenge { res in
                                DispatchQueue.main.async {
                                    switch res {
                                    case .success:
                                        panel.setUnlockReady("Enter the new 6-digit code shown on your Mac.")
                                    case .failure(let err):
                                        panel.setUnlockError(err.localizedDescription, allowRetry: false)
                                    }
                                }
                            }
                        case .failure(let err):
                            panel.setUnlockError(err.localizedDescription, allowRetry: false)
                        }
                    }
                }
            },
            onRequestNewCode: {
                panel.setUnlockConnecting("Requesting a new code…")
                client.requestChallenge { result in
                    DispatchQueue.main.async {
                        switch result {
                        case .success:
                            panel.setUnlockReady(ready)
                        case .failure(let err):
                            panel.setUnlockError(err.localizedDescription, allowRetry: false)
                        }
                    }
                }
            },
            onCancel: { client.cancelChallenge() }
        )

        if !client.hasPendingChallenge {
            client.requestChallenge { result in
                DispatchQueue.main.async {
                    switch result {
                    case .success:
                        panel.setUnlockReady(ready)
                    case .failure(let err):
                        panel.setUnlockError(err.localizedDescription, allowRetry: false)
                    }
                }
            }
        } else {
            panel.setUnlockReady(ready)
        }
    }

    // MARK: Page messages

    private static func handle(page: RTWebPage, text: String?) {
        guard let text else {
            if lastFocusedPage === page { lastFocusedPage = nil }
            if offer?.page === page { closeList() }
            if filling?.page === page { filling = nil }
            return
        }
        guard isOn,
              let data = text.data(using: .utf8),
              let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = message["type"] as? String else { return }
        lastFocusedPage = page
        let current = offer?.page === page ? offer : nil

        switch type {
        case "offer":
            guard let new = Offer(page: page, message: message) else { return }
            closeList()
            guard filling == nil else { return tell(new, isShown: false) }
            offer = new
            findSuggestions(for: new)

        case "typed":
            guard let current, let text = message["text"] as? String else { return }
            current.typed = text
            show(current)

        case "hide":
            if current != nil { list.hide() }

        case "place":
            if let current, current.place(message) { show(current) }

        case "key":
            guard current != nil, list.isShown else { return }
            switch message["key"] as? String {
            case "ArrowDown": list.move(by: 1)
            case "ArrowUp": list.move(by: -1)
            case "Enter": list.chooseActive()
            default: break
            }

        case "close":
            if current != nil { closeList(tellingPage: false) }

        case "filled":
            guard let done = filling, done.page === page else { return }
            filling = nil
            if message["ok"] as? Bool != true { say("Couldn’t find where to fill this in.", at: done) }

        case "resolveSave":
            guard let password = message["password"] as? String, !password.isEmpty else { return }
            let detected = (message["username"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let generated = (message["generated"] as? Bool) ?? false
            let newPwCtx = (message["newPwCtx"] as? Bool) ?? false
            page.findURL { rawURL in
                guard let url = rawURL, PasswordsHelperLogic.isSupportedCredentialURL(url) else { return }
                client.resolveAndSave(tabId: Int(page.tabNumber), url: url, detectedUsername: detected, password: password, generated: generated, newPwCtx: newPwCtx)
                // It's saved once unlocked. Nobody has seen this password, so don't let it get lost.
                if generated, !client.isReady { DispatchQueue.main.async { beginUnlockFlow(for: page, toSave: true) } }
            }

        default:
            break
        }
    }

    // MARK: The list

    private static func findSuggestions(for new: Offer) {
        if new.wantsOnlyNew { return show(new) }
        new.page.findURL { rawURL in
            guard new === offer else { return }
            guard let url = rawURL, PasswordsHelperLogic.isSupportedCredentialURL(url) else { return closeList() }
            new.url = url
            guard client.isReady else {
                new.isLocked = true
                return show(new)
            }
            let tab = Int(new.page.tabNumber)
            func found(_ error: Error?) {
                guard new === offer else { return }
                if case PasswordsClientError.notUnlocked? = error { new.isLocked = true }
                show(new)
            }
            if new.isCode {
                client.getCodes(tabId: tab, urls: urls(of: new.page, at: url)) { result in
                    DispatchQueue.main.async { new.codes = (try? result.get()) ?? []; found(result.error) }
                }
            } else {
                client.getLoginNames(tabId: tab, url: url) { result in
                    DispatchQueue.main.async { new.logins = (try? result.get()) ?? []; found(result.error) }
                }
            }
        }
    }

    private static func suggestions(for offer: Offer) -> [Suggestion] {
        var all: [Suggestion] = offer.suggested.enumerated().map { index, each in
            Suggestion(title: each.label, detail: each.value, isCode: true, choose: { choose(offer) { offer.page.send("use", detail: ["index": index]) } })
        }
        if offer.isLocked {
            if offer.isSure {
                all.append(Suggestion(symbol: "lock.fill", title: "Unlock Apple Passwords…", startsGroup: true, choose: { choose(offer) { beginUnlockFlow(for: offer.page) } }))
            }
        } else if offer.isCode {
            all += offer.codes.map { code in
                let account = [code.username, code.domain].filter { !$0.isEmpty }.joined(separator: " — ")
                let detail = !account.isEmpty ? account : code.isGenerated ? "From Passwords" : code.source.isEmpty ? "" : "From \(code.source)"
                return Suggestion(title: "Verification Code", detail: detail, choose: { choose(offer) { fill(code, for: offer) } })
            }
        } else {
            for (index, login) in PasswordsHelperLogic.matching(offer.logins, typed: offer.typed).enumerated() {
                all.append(Suggestion(title: login.username.isEmpty ? "(no username)" : login.username, startsGroup: index == 0, choose: { choose(offer) { pick(login, for: offer) } }))
            }
        }
        if !offer.isCode, offer.typed.isEmpty, offer.page.isTopFrame, RTPasskeyIsWanted(offer.page.tabNumber) {
            all.append(Suggestion(symbol: "person.badge.key.fill", title: "Use a Passkey…", startsGroup: true, choose: { choose(offer) { RTPasskeyPicked(offer.page.tabNumber) } }))
        }
        return all
    }

    private static func show(_ current: Offer) {
        let all = suggestions(for: current)
        guard !all.isEmpty else {
            // Typing less can bring some back.
            if current.typed.isEmpty { closeList() } else { list.hide(); tell(current, isShown: false, isOver: false) }
            return
        }
        // Return takes the first one, so it takes a passkey only once someone has moved to it.
        show(all, for: current, selectsFirst: all[0].symbol != "person.badge.key.fill")
    }

    private static func show(_ suggestions: [Suggestion], for current: Offer, selectsFirst: Bool) {
        current.page.findPlace { place in
            guard current === offer else { return }
            guard let view = current.page.view, let window = view.window, window.isKeyWindow, window.attachedSheet == nil, !view.isHiddenOrHasHiddenAncestor else { return closeList() }
            let scale = current.ratio / window.backingScaleFactor
            let shown = current.page.shownPart
            var field = current.rect.offsetBy(dx: place.x, dy: place.y).applying(.init(scaleX: scale, y: scale))
            if current.page.isTopFrame { field.origin.y += shown.minY }
            guard field.intersects(shown) else { return closeList() }
            if !view.isFlipped { field.origin.y = view.bounds.height - field.maxY }
            list.show(suggestions, at: window.convertToScreen(view.convert(field, to: nil)), in: window, selectsFirst: selectsFirst)
            tell(current, isShown: true)
            // A frame doesn't know that the page around it scrolls.
            if !current.page.isTopFrame, scrollMonitor == nil {
                scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
                    if event.window === list.window { closeList() }
                    return event
                }
            }
        }
    }

    /// The page only gets to know whether there is one, and whether Return is for it.
    private static func tell(_ offer: Offer, isShown: Bool, isOver: Bool = true) {
        offer.page.send("list", detail: ["number": offer.number, "isShown": isShown, "hasActive": list.hasActive, "isOver": isOver && !isShown])
    }

    private static func closeList(tellingPage: Bool = true) {
        list.hide()
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        scrollMonitor = nil
        if let old = offer, tellingPage { tell(old, isShown: false) }
        offer = nil
    }

    /// The page keeps the field in mind, and that nobody typed since.
    private static func choose(_ offer: Offer, then act: () -> Void) {
        closeList(tellingPage: false)
        offer.page.send("chosen", detail: ["number": offer.number])
        act()
    }

    private static func say(_ problem: String, at old: Offer) {
        guard offer == nil else { return }
        offer = old
        show([Suggestion(symbol: nil, title: problem)], for: old, selectsFirst: false)
    }

    // MARK: Filling in

    private static func urls(of page: RTWebPage, at url: String) -> [String] {
        page.isTopFrame ? [url] : [url] + [page.topURL].compactMap { $0 }
    }

    private static func pick(_ login: SavedLogin, for offer: Offer) {
        // The first of two steps only wants a name, so there's no need for the password or Touch ID yet.
        if !offer.hasPasswordField, !login.username.isEmpty {
            offer.page.send("name", detail: ["username": login.username])
            return client.prefer(username: login.username, on: offer.url)
        }
        // It's asked again, because the page can have changed since.
        offer.page.findURL { rawURL in
            guard let url = rawURL, url == offer.url || PasswordsHelperLogic.origin(of: url) == PasswordsHelperLogic.origin(of: offer.url) else { return }
            fill(login: login.username, in: offer.page, url: url, for: offer)
        }
    }

    private static func fill(_ code: SavedCode, for offer: Offer) {
        filling = offer
        client.currentCode(code, tabId: Int(offer.page.tabNumber), urls: urls(of: offer.page, at: offer.url)) { result in
            DispatchQueue.main.async {
                guard filling === offer else { return }
                guard let text = try? result.get(), let host = PasswordsHelperLogic.host(of: offer.url) else {
                    filling = nil
                    return say("Apple Passwords didn’t give a code.", at: offer)
                }
                offer.page.send("code", detail: ["code": text, "host": host])
            }
        }
    }

    private static func fill(login username: String, in page: RTWebPage, url: String, for offer: Offer? = nil) {
        guard let host = PasswordsHelperLogic.host(of: url) else { return }
        filling = offer
        client.getPassword(tabId: Int(page.tabNumber), url: url, username: username) { result in
            DispatchQueue.main.async {
                guard filling === offer else { return }
                if case .success(let found?) = result {
                    return page.send("fill", detail: ["username": found.username, "password": found.password, "host": host])
                }
                filling = nil
                if case .failure(PasswordsClientError.notUnlocked) = result { return beginUnlockFlow(for: page) }
                if let offer { say(result.error == nil ? "No password saved for this account." : "Apple Passwords didn’t give the password.", at: offer) }
            }
        }
    }
}

private extension Result {
    var error: Error? { if case .failure(let error) = self { error } else { nil } }
}
