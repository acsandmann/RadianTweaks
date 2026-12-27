// Coordinates the Apple Passwords client, isolated page script messages, native unlock panel, and Edit menu item.
import AppKit

@objc(RTApplePasswords) final class ApplePasswordsController: NSObject {
    private static let client = PasswordsClient { RTSupport("bin/apple-passwords") }
    private static let panel = PasswordsPanelController()
    private static var script: RTWebScript?
    private static var menuItem: NSMenuItem?
    private static weak var lastFocusedPage: RTWebPage?
    private static var isOn = false
    /// What the last list of codes had, so that a page only gets the one someone picks.
    private static var codes: (page: RTWebPage?, list: [SavedCode]) = (nil, [])
    private static var terminationObserver: Any?
    private static var launchObserver: Any?

    @objc static var isSupported: Bool {
        guard RTHasWebPages() else { return false }
        let appleHelper = "/System/Cryptexes/App/System/Library/CoreServices/PasswordManagerBrowserExtensionHelper.app/Contents/MacOS/PasswordManagerBrowserExtensionHelper"
        return FileManager.default.isExecutableFile(atPath: appleHelper)
            || FileManager.default.fileExists(atPath: "/Library/Google/Chrome/NativeMessagingHosts/com.apple.passwordmanager.json")
    }

    @objc static func install(scriptSource: String, onFailed: @escaping () -> Void) {
        guard script == nil else { return }
        client.onStateChange = { state in
            if state == .unlocked {
                lastFocusedPage?.send("rtPasswordsUnlocked", detail: [:])
            }
        }
        client.onNewCode = { lastFocusedPage?.send("rtPasswordsLookAgain", detail: [:]) }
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
        terminationObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            client.disconnect()
        }
        launchObserver = NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification, object: nil, queue: .main) { _ in
            if isOn { installMenuItem() }
        }
    }

    @objc static var isTurnedOn: Bool { isOn }

    /// There's something new to suggest in a tab.
    @objc static func lookAgain(inTab tab: Int32) {
        if isOn, let page = lastFocusedPage, page.tabNumber == tab { page.send("rtPasswordsLookAgain", detail: [:]) }
    }

    @objc static func turn(_ on: Bool) {
        isOn = on
        script?.on = on
        if on {
            installMenuItem()
        } else {
            removeMenuItem()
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
                            onSelect: { login in fill(login: login.username, in: page, url: url, replyId: nil) },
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
            onUnlocked: {
                page?.send("rtPasswordsUnlocked", detail: [:])
            }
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
            if codes.page === page { codes = (nil, []) }
            return
        }
        guard isOn,
              let data = text.data(using: .utf8),
              let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = message["type"] as? String else { return }

        let requestId = message["id"] as? String
        let answer: ([String: Any]) -> Void = { detail in
            guard let requestId else { return }
            var detail = detail
            if type == "inlineLogins", page.isTopFrame { detail["passkey"] = RTPasskeyIsWanted(page.tabNumber) }
            DispatchQueue.main.async { page.send(requestId, detail: detail) }
        }

        lastFocusedPage = page

        switch type {
        case "inlineLogins":
            page.findURL { rawURL in
                guard let url = rawURL, PasswordsHelperLogic.isSupportedCredentialURL(url) else {
                    return answer(["ok": false, "error": "unsupported"])
                }
                if !client.isReady {
                    return answer(["ok": true, "locked": true, "logins": []])
                }
                client.getLoginNames(tabId: Int(page.tabNumber), url: url) { result in
                    switch result {
                    case .success(let logins):
                        let list = logins.map { ["username": $0.username] }
                        answer(["ok": true, "locked": false, "logins": list])
                    case .failure(PasswordsClientError.notUnlocked):
                        answer(["ok": true, "locked": true, "logins": []])
                    case .failure:
                        answer(["ok": true, "locked": false, "logins": []])
                    }
                }
            }

        case "picked":
            guard let username = message["username"] as? String, !username.isEmpty else { return }
            page.findURL { if let url = $0 { client.prefer(username: username, on: url) } }

        case "passkey":
            if page.isTopFrame { RTPasskeyPicked(page.tabNumber) }

        case "codes":
            page.findURL { rawURL in
                guard let url = rawURL, PasswordsHelperLogic.isSupportedCredentialURL(url) else { return answer([:]) }
                if !client.isReady { return answer(["locked": true]) }
                client.getCodes(tabId: Int(page.tabNumber), urls: urls(of: page, at: url)) { result in
                    DispatchQueue.main.async {
                        let list = (try? result.get()) ?? []
                        codes = (page, list)
                        answer(["codes": list.map { ["name": $0.username, "domain": $0.domain, "source": $0.isGenerated ? "Passwords" : $0.source] }])
                    }
                }
            }

        case "fillCode":
            guard let index = message["index"] as? Int, codes.page === page, codes.list.indices.contains(index) else { return answer([:]) }
            let code = codes.list[index]
            page.findURL { rawURL in
                guard let url = rawURL, PasswordsHelperLogic.isSupportedCredentialURL(url), let host = PasswordsHelperLogic.host(of: url) else { return answer([:]) }
                client.currentCode(code, tabId: Int(page.tabNumber), urls: urls(of: page, at: url)) { result in
                    DispatchQueue.main.async {
                        guard let text = try? result.get() else { return answer(["error": "Apple Passwords didn’t give a code."]) }
                        page.send("rtPasswordsFillCode", detail: ["code": text, "expectedHost": host])
                        answer(["filled": true])
                    }
                }
            }

        case "unlock":
            DispatchQueue.main.async {
                beginUnlockFlow(for: page)
                answer(["ok": true])
            }

        case "inlineFill":
            guard let username = message["username"] as? String else {
                return answer(["ok": false, "filled": false])
            }
            page.findURL { rawURL in
                guard let url = rawURL, PasswordsHelperLogic.isSupportedCredentialURL(url) else {
                    return answer(["ok": false, "filled": false])
                }
                if !client.isReady {
                    DispatchQueue.main.async { beginUnlockFlow(for: page) }
                    return answer(["ok": true, "locked": true, "filled": false])
                }
                fill(login: username, in: page, url: url, replyId: requestId)
            }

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

    private static func urls(of page: RTWebPage, at url: String) -> [String] {
        page.isTopFrame ? [url] : [url] + [page.topURL].compactMap { $0 }
    }

    private static func fill(login username: String, in page: RTWebPage, url: String, replyId: String?) {
        guard let host = PasswordsHelperLogic.host(of: url) else {
            if let replyId { DispatchQueue.main.async { page.send(replyId, detail: ["ok": false, "filled": false]) } }
            return
        }
        client.getPassword(tabId: Int(page.tabNumber), url: url, username: username) { result in
            DispatchQueue.main.async {
                switch result {
                case .success(let cred?):
                    page.send("rtPasswordsFill", detail: [
                        "username": cred.username,
                        "password": cred.password,
                        "expectedHost": host,
                    ])
                    if let replyId { page.send(replyId, detail: ["ok": true, "filled": true]) }
                case .failure(PasswordsClientError.notUnlocked):
                    beginUnlockFlow(for: page)
                    if let replyId { page.send(replyId, detail: ["ok": true, "locked": true, "filled": false]) }
                case .success:
                    if let replyId { page.send(replyId, detail: ["ok": true, "filled": false, "error": "No password saved for this account."]) }
                case .failure:
                    if let replyId { page.send(replyId, detail: ["ok": true, "filled": false, "error": "Apple Passwords didn’t give the password."]) }
                }
            }
        }
    }
}
