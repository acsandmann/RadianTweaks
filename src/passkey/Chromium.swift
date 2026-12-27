// Asks for a passkey in a browser made from Chromium that Apple has approved, like Chrome or Helium. macOS checks
// which browser is asking, so it has to be the real one, as it is. This opens it with an empty profile of its own,
// apart from the one people use, and tells it what to do through a pipe that no other program can reach. macOS
// then shows its own prompt on a small floating window. The browser and its profile are gone when there's an answer.
import AppKit
import Security

final class Chromium {
    /// These go first. Any other that macOS lets use passkeys will do, except Brave.
    private static let known = ["net.imput.helium", "com.google.Chrome", "com.microsoft.edgemac", "com.vivaldi.Vivaldi"]

    static func find() -> [URL] {
        let apps = NSWorkspace.shared.urlsForApplications(toOpen: URL(string: "https://example.com")!).compactMap { app -> (Int, URL)? in
            guard let bundle = Bundle(url: app), bundle.bundleIdentifier?.hasPrefix("com.brave.") == false,
                  let name = bundle.executableURL?.lastPathComponent,
                  // Chrome, and what's made from it. Others that use Chromium start in their own way.
                  FileManager.default.fileExists(atPath: "\(app.path)/Contents/Frameworks/\(name) Framework.framework"),
                  isApproved(app) else { return nil }
            return (known.firstIndex(of: bundle.bundleIdentifier ?? "") ?? known.count, app)
        }
        return apps.sorted { ($0.0, $0.1.path) < ($1.0, $1.1.path) }.map(\.1)
    }

    private static func isApproved(_ app: URL) -> Bool {
        var code: SecStaticCode?, info: CFDictionary?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess else { return false }
        let entitlements = (info as? [String: Any])?[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        return entitlements?["com.apple.developer.web-browser.public-key-credential"] as? Bool == true
    }

    private let app: URL
    private let profile = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("radiantweaks-passkey-" + UUID().uuidString)
    private let front = NSWorkspace.shared.frontmostApplication
    private var process: pid_t = 0
    private var input: Int32 = -1, output: Int32 = -1
    private var unread = Data(), last = 0, answers: [Int: [String: Any]] = [:]
    private var window = "", page = ""  // the target, and the session that talks to it
    private var address = "", leadsElsewhere = false, isSecure = false
    private var wasInFront = false, letGo = false, lastRaised = Date.distantPast

    init(_ app: URL) { self.app = app }

    // MARK: Asking

    func ask(_ request: Request) throws -> String {
        do {
            try open()
            try openPage()
        } catch {
            // Nobody has seen anything yet, so another browser can try.
            if cancelled { throw error }
            throw Problem.unusable
        }
        try load(request.origin)
        try showWindow(at: request.center)
        try useTestPasskeys()
        running?.activate()
        _ = try call("Page.bringToFront", in: page)
        // It usually has the focus by now. If macOS doesn't give it, the prompt still shows.
        try? wait(2, or: .closed) { try run("document.hasFocus()") as? Bool == true }

        let asking = try send("Runtime.evaluate", ["expression": request.script(keepsNothing: true), "awaitPromise": true, "returnByValue": true, "userGesture": true], in: page)
        do {
            let result = try answer(to: asking, within: 5 * 60, meanwhile: stayInFront)
            guard let answer = value(result) as? String else { throw Problem.failed("The passkey request didn't finish.") }
            return answer
        } catch {
            // macOS refuses the next request until this one has ended, so end it before the browser goes.
            cancelled = false
            if (try? send("Runtime.evaluate", ["expression": "stopAsking()"], in: page)) != nil { _ = try? answer(to: asking, within: 2) }
            throw error
        }
    }

    /// Opens a page that nobody gets to see: in the corner, behind every other window, and on its way to the Dock from
    /// the start, so apps that tile windows leave it alone.
    private func openPage() throws {
        guard let target = try call("Target.createTarget", ["url": "about:blank", "newWindow": true, "background": true, "windowState": "minimized",
                                                            "left": 9999, "top": 9999, "width": 100, "height": 100])["targetId"] as? String
        else { throw Problem.failed("\(name) didn't open a window.") }
        window = target
        page = try attach(target)
    }

    /// The prompt needs a window of the browser to show on. A picture-in-picture one floats above the others, so apps
    /// that tile windows leave it alone. It belongs to the same site as the page that opens it.
    private func showWindow(at center: CGPoint) throws {
        let opener = window, origin = try run("origin") as? String
        let opened = try call("Runtime.evaluate", ["expression": "documentPictureInPicture.requestWindow({ width: \(Int(size.width)), height: \(Int(size.height)) }).then(() => {})", "awaitPromise": true, "userGesture": true], in: page)
        if opened["exceptionDetails"] != nil { throw Problem.unusable }  // too old, or without such windows
        try wait(10, or: .failed("\(name) didn't open a window.")) {
            let targets = try call("Target.getTargets")["targetInfos"] as? [[String: Any]] ?? []
            window = targets.first { $0["type"] as? String == "page" && $0["openerId"] as? String == opener }?["targetId"] as? String ?? opener
            return window != opener
        }
        page = try attach(window)
        guard try run("document.documentElement.style.colorScheme = 'light dark'; origin") as? String == origin,
              let id = try call("Browser.getWindowForTarget", ["targetId": window])["windowId"] else { throw Problem.failed("\(name) opened another page.") }
        _ = try call("Browser.setWindowBounds", ["windowId": id, "bounds": ["left": Int(center.x - size.width / 2), "top": Int(center.y - size.height)]])
    }

    /// Touch ID only works on the prompt while it has the focus. With focus that follows the mouse, it's easily lost, so
    /// this takes it back, but not from someone who clicked or typed to go elsewhere, or from a prompt of macOS's own.
    private func stayInFront() {
        RunLoop.current.run(mode: .default, before: Date())  // or it doesn't hear of changes
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier == process { (wasInFront, letGo) = (true, false); return }
        if wasInFront {
            wasInFront = false
            let last = [CGEventType.leftMouseDown, .rightMouseDown, .keyDown].map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? 0
            letGo = last < 0.6
        }
        guard !letGo, front?.activationPolicy == .regular, -lastRaised.timeIntervalSinceNow > 0.5 else { return }
        lastRaised = Date()
        running?.activate()
    }

    /// The page has to come from the site, over a connection the browser has checked. Nothing in it is needed, so it's
    /// not allowed to run or load anything.
    private func load(_ origin: String) throws {
        _ = try call("Security.enable", in: page)
        _ = try call("Fetch.enable", ["patterns": [["urlPattern": "*"], ["urlPattern": "*", "requestStage": "Response"]]], in: page)
        // Any address will do, even a missing one, but not one that leads to another site.
        for path in ["/robots.txt", "/.well-known/webauthn", "/favicon.ico", "/404"] {
            (address, leadsElsewhere, isSecure) = (origin + path, false, false)
            let problem = try call("Page.navigate", ["url": address], in: page, within: 20)["errorText"] as? String
            if leadsElsewhere { continue }
            if let problem { throw Problem.failed("\(name) couldn't open \(origin): \(problem)") }
            try wait(20, or: .failed("\(name) couldn't open \(origin).")) {
                try run("document.body && document.readyState !== 'loading' && location.origin") as? String == origin
            }
            // Chromium would check this itself, but not for a window that floats. Sites on this Mac don't need it.
            if origin.hasPrefix("https:") { try wait(5, or: .failed("The connection to \(origin) isn't secure.")) { isSecure } }
            return
        }
        throw Problem.failed("\(origin) only leads to other sites.")
    }

    private func paused(_ event: [String: Any]) throws {
        guard let request = event["requestId"] as? String else { return }
        let url = (event["request"] as? [String: Any])?["url"] as? String
        guard event["resourceType"] as? String == "Document", url == address else {
            return _ = try send("Fetch.failRequest", ["requestId": request, "errorReason": "BlockedByClient"], in: page)
        }
        guard let status = event["responseStatusCode"] as? Int else { return _ = try send("Fetch.continueRequest", ["requestId": request], in: page) }
        if [301, 302, 303, 307, 308].contains(status) {
            leadsElsewhere = true
            return _ = try send("Fetch.failRequest", ["requestId": request, "errorReason": "Aborted"], in: page)
        }
        _ = try send("Fetch.continueResponse", ["requestId": request, "responseCode": 200, "responsePhrase": "OK", "responseHeaders": [
            ["name": "Content-Type", "value": "text/html"], ["name": "Content-Security-Policy", "value": "default-src 'none'"]]], in: page)
    }

    /// Tests can't use Touch ID, so they get passkeys that Chromium makes up. Those only work for as long as this runs.
    private func useTestPasskeys() throws {
        guard let kind = ProcessInfo.processInfo.environment["RADIAN_PASSKEY_TEST"] else { return }
        _ = try call("WebAuthn.enable", in: page)
        let id = try call("WebAuthn.addVirtualAuthenticator", ["options": ["protocol": "ctap2", "transport": "internal", "hasResidentKey": true,
            "hasUserVerification": true, "isUserVerified": true, "defaultBackupEligibility": kind != "local"]], in: page)["authenticatorId"] as? String ?? ""
        guard kind == "get" else { return }
        // A key to sign in with.
        let key = SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256] as CFDictionary, nil)
        guard let raw = key.flatMap({ SecKeyCopyExternalRepresentation($0, nil) }) as Data?, let host = URL(string: address)?.host else { return }
        // PKCS #8: what it is, then the private part, then the public part.
        let head: [UInt8] = [0x30, 0x81, 0x87, 0x02, 0x01, 0x00, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x08, 0x2a, 0x86, 0x48,
                             0xce, 0x3d, 0x03, 0x01, 0x07, 0x04, 0x6d, 0x30, 0x6b, 0x02, 0x01, 0x01, 0x04, 0x20]
        let pkcs8 = Data(head) + raw.suffix(32) + Data([0xa1, 0x44, 0x03, 0x42, 0x00]) + raw.prefix(65)
        _ = try call("WebAuthn.addCredential", ["authenticatorId": id, "credential": ["credentialId": "AQID/w==", "isResidentCredential": true,
            "rpId": host, "privateKey": pkcs8.base64EncodedString(), "userHandle": "CQ==", "signCount": 1, "backupEligibility": true, "backupState": true]], in: page)
    }

    // MARK: The browser

    private var running: NSRunningApplication? { NSRunningApplication(processIdentifier: process) }

    private var name: String { app.deletingPathExtension().lastPathComponent }

    private func open() throws {
        // New passkeys go to Apple Passwords, and not into this profile. A window that floats has no connection of its
        // own, which Chromium takes for a broken one. load checks the one of the page it belongs to instead.
        let settings = try JSONSerialization.data(withJSONObject: ["webauthn": ["create_in_icloud_keychain": true, "allow_with_broken_certs": true]])
        let folder = profile.appendingPathComponent("Default")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try settings.write(to: folder.appendingPathComponent("Preferences"))

        var commands: [Int32] = [0, 0], results: [Int32] = [0, 0]
        guard let path = Bundle(url: app)?.executablePath, pipe(&commands) == 0, pipe(&results) == 0 else { throw Problem.failed("\(name) can't be opened.") }
        // Chromium reads commands from 3 and answers on 4. It gets nothing else that's open here.
        var files: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&files)
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&files); posix_spawnattr_destroy(&attributes) }
        let theirs = [fcntl(commands[0], F_DUPFD, 10), fcntl(results[1], F_DUPFD, 10)]
        (input, output) = (fcntl(commands[1], F_DUPFD, 10), fcntl(results[0], F_DUPFD, 10))
        (commands + results).forEach { close($0) }
        defer { theirs.forEach { close($0) } }
        for file in 0...2 { posix_spawn_file_actions_addopen(&files, Int32(file), "/dev/null", O_RDWR, 0) }
        posix_spawn_file_actions_adddup2(&files, theirs[0], 3)
        posix_spawn_file_actions_adddup2(&files, theirs[1], 4)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        _ = disclaim(&attributes)

        let arguments = [path, "--user-data-dir=\(profile.path)", "--remote-debugging-pipe", "--no-startup-window", "--no-first-run",
                         "--no-default-browser-check", "--use-mock-keychain", "--disable-sync", "--disable-extensions", "--disable-breakpad",
                         "--disable-component-update", "--disable-background-networking", "--disable-features=MediaRouter,OptimizationHints"]
        let environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DYLD_") }.map { "\($0)=\($1)" }
        var argv = arguments.map { strdup($0) } + [nil], envp = environment.map { strdup($0) } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        guard posix_spawn(&process, path, &files, &attributes, &argv, &envp) == 0 else {
            process = 0
            throw Problem.failed("\(name) can't be opened.")
        }
        _ = try call("Target.setDiscoverTargets", ["discover": true], within: 12)
    }

    func quit() {
        let wasCancelled = cancelled
        cancelled = false
        defer { cancelled = wasCancelled }
        if process != 0 {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == process { front?.activate() }
            _ = try? send("Browser.close")
            var status: Int32 = 0
            func gone(_ seconds: Double) -> Bool { (try? wait(seconds, or: .closed) { waitpid(process, &status, WNOHANG) != 0 }) != nil }
            if !gone(3) {
                kill(process, SIGTERM)
                if !gone(2) { kill(process, SIGKILL); waitpid(process, &status, 0) }
            }
            close(input)
            close(output)
        }
        // Its other processes can still be writing for a moment.
        for _ in 0..<10 where (try? profile.checkResourceIsReachable()) == true {
            try? FileManager.default.removeItem(at: profile)
            usleep(50_000)
        }
    }

    // MARK: Messages

    private func attach(_ target: String) throws -> String {
        guard let session = try call("Target.attachToTarget", ["targetId": target, "flatten": true])["sessionId"] as? String else { throw Problem.closed }
        return session
    }

    private func value(_ result: [String: Any]) -> Any? { (result["result"] as? [String: Any])?["value"] }

    private func run(_ expression: String) throws -> Any? { value(try call("Runtime.evaluate", ["expression": expression, "returnByValue": true], in: page)) }

    private func call(_ method: String, _ parameters: [String: Any] = [:], in session: String? = nil, within seconds: Double = 10) throws -> [String: Any] {
        try answer(to: send(method, parameters, in: session), within: seconds)
    }

    private func send(_ method: String, _ parameters: [String: Any] = [:], in session: String? = nil) throws -> Int {
        last += 1
        var message: [String: Any] = ["id": last, "method": method, "params": parameters]
        message["sessionId"] = session
        let data = try JSONSerialization.data(withJSONObject: message) + [0]
        guard data.withUnsafeBytes({ bytes in
            var sent = 0
            while sent < bytes.count {
                let count = write(input, bytes.baseAddress! + sent, bytes.count - sent)
                if count < 0, errno == EINTR { continue }
                if count <= 0 { return false }
                sent += count
            }
            return true
        }) else { throw Problem.closed }
        return last
    }

    private func answer(to message: Int, within seconds: Double, meanwhile: () -> Void = {}) throws -> [String: Any] {
        let end = Date(timeIntervalSinceNow: seconds)
        while true {
            if let answer = answers.removeValue(forKey: message) {
                if let problem = (answer["error"] as? [String: Any])?["message"] as? String { throw Problem.failed("\(name): \(problem)") }
                return answer["result"] as? [String: Any] ?? [:]
            }
            if cancelled { throw Problem.failed("Cancelled.") }
            if Date() > end { throw Problem.failed("\(name) took too long.") }
            meanwhile()
            try read()
        }
    }

    /// Reads what has come in, after waiting a moment for it.
    private func read() throws {
        var ready = pollfd(fd: output, events: Int16(POLLIN), revents: 0)
        guard poll(&ready, 1, 50) > 0 else { return }
        var bytes = [UInt8](repeating: 0, count: 65536)
        let count = Darwin.read(output, &bytes, bytes.count)
        if count < 0, errno == EINTR { return }
        guard count > 0 else { throw Problem.closed }  // it quit
        unread.append(contentsOf: bytes[..<count])
        while let end = unread.firstIndex(of: 0) {
            let message = (try? JSONSerialization.jsonObject(with: unread[unread.startIndex..<end])) as? [String: Any] ?? [:]
            unread = Data(unread[(end + 1)...])
            if let id = message["id"] as? Int { answers[id] = message; continue }
            let event = message["params"] as? [String: Any] ?? [:]
            switch message["method"] as? String {
            case "Fetch.requestPaused": try paused(event)
            case "Security.visibleSecurityStateChanged" where message["sessionId"] as? String == page:
                isSecure = (event["visibleSecurityState"] as? [String: Any])?["securityState"] as? String == "secure"
            case "Target.targetDestroyed" where !window.isEmpty && event["targetId"] as? String == window: throw Problem.closed
            default: break
            }
        }
    }
}
