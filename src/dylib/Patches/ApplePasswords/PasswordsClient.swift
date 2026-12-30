// Native client for macOS PasswordManagerBrowserExtensionHelper over bin/apple-passwords.
// Runs all framing, SRP-6a crypto, credential caching, MRU ordering, and deferred saves inside Radian.
import Foundation
import os

struct SavedLogin: Equatable {
    let username: String
    let sites: [String]
}

struct FilledCredential: Equatable {
    let username: String
    let password: String
    let sites: [String]
}

/// A code to sign in with, from Passwords, Messages or Mail.
struct SavedCode: Equatable {
    let username: String
    let domain: String
    let source: String
    let code: String
    /// Passwords makes a new one every 30 seconds, so this kind is asked for again when it's used.
    var isGenerated: Bool { source == "totp" }

    init?(_ entry: [String: Any]) {
        func text(_ key: String) -> String { entry[key] as? String ?? (entry[key] as? NSNumber)?.stringValue ?? "" }
        (username, domain, source, code) = (text("username"), text("domain"), text("source"), text("code"))
        if code.isEmpty && !isGenerated { return nil }
    }
}

enum PasswordsState: Equatable {
    case disconnected
    case connecting
    case needsPin
    case unlocked
    case unavailable(String)
}

enum PasswordsHelperLogic {
    static let allowlistedIframeHosts: [String] = [
        "accounts.google.com", "adyen.com", "affirm.com", "afterpay.com", "amazon.com", "amazoncognito.com",
        "appleid.apple.com", "atlassian.com", "auth0.com", "authkit.app", "awsapps.com", "b2clogin.com",
        "beyondidentity.com", "cash.app", "ciamlogin.com", "clearpay.co.uk", "clerk.accounts.dev", "clerk.com",
        "corbado.io", "cyberark.cloud", "delinea.app", "descope.com", "descope.io", "discord.com",
        "dropbox.com", "duosecurity.com", "dynamicauth.com", "facebook.com", "finicity.com", "force.com",
        "forgeblocks.com", "forgerock.com", "forgerock.io", "frontegg.com", "fusionauth.io", "github.com",
        "gitlab.com", "hanko.io", "idaptive.app", "jumpcloud.com", "kakao.com", "kinde.com", "klarna.com",
        "line.me", "link.com", "linkedin.com", "live.com", "loginradius.com", "magic.link",
        "microsoftonline.com", "mojoauth.com", "moneydesktop.com", "naver.com", "okta-emea.com", "okta.com",
        "oktapreview.com", "onelogin.com", "openlogin.com", "ory.sh", "oryapis.com", "paypal.com",
        "phasetwo.io", "ping-eng.com", "pingidentity.com", "pingone.com", "plaid.com", "privy.io",
        "propelauth.com", "propelauthtest.com", "razorpay.com", "reddit.com", "sailpoint.com", "salesforce.com",
        "secureauth.com", "securid.com", "shop.app", "shopify.com", "slack.com", "spotify.com", "stripe.com",
        "stytch.com", "supertokens.com", "tink.com", "transmitsecurity.io", "truelayer.com", "twitch.tv",
        "twitter.com", "userfront.com", "venmo.com", "verify.ibm.com", "vk.com", "web3auth.io", "workos.com",
        "x.com", "xecurify.com", "yahoo.com", "yandex.com", "yandex.ru", "zitadel.cloud",
    ]

    static func isLocalDevHost(_ host: String) -> Bool {
        let h = host.lowercased()
        return h == "localhost" || h == "127.0.0.1" || h == "[::1]" || h.hasSuffix(".localhost") || h.hasSuffix(".test")
    }

    static func isSupportedCredentialURL(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString), let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        return scheme == "https" || (scheme == "http" && isLocalDevHost(host))
    }

    static func host(of urlString: String) -> String? {
        guard let url = URL(string: urlString), let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        return host
    }

    static func origin(of urlString: String) -> String? {
        guard let url = URL(string: urlString), let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
        if let port = url.port { return "\(scheme)://\(host):\(port)" }
        return "\(scheme)://\(host)"
    }

    static func isAllowlistedLoginHost(_ host: String) -> Bool {
        let h = host.lowercased()
        return allowlistedIframeHosts.contains { h == $0 || h.hasSuffix("." + $0) }
    }

    static func isAllowedFrame(url: String, topURL: String?, isTopFrame: Bool) -> Bool {
        guard isSupportedCredentialURL(url), let frameHost = host(of: url) else { return false }
        if isTopFrame { return true }
        if isAllowlistedLoginHost(frameHost) { return true }
        if let topURL, let topOrigin = origin(of: topURL), let frameOrigin = origin(of: url) {
            return topOrigin == frameOrigin
        }
        return false
    }

    static func normalizeUsername(_ u: String) -> String {
        let nfc = u.precomposedStringWithCanonicalMapping
        let stripped = nfc.unicodeScalars.filter { scalar in
            !(scalar.value == 0x200B || scalar.value == 0x200C || scalar.value == 0x200D || scalar.value == 0xFEFF)
        }
        return String(String.UnicodeScalarView(stripped)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func uniqueByUsername(_ logins: [SavedLogin]) -> [SavedLogin] {
        var seen = Set<String>()
        return logins.filter { login in
            let key = normalizeUsername(login.username)
            return seen.insert(key).inserted
        }
    }

    /// The ones for what someone has typed so far. Those that start with it go first.
    static func matching(_ logins: [SavedLogin], typed: String) -> [SavedLogin] {
        let text = normalizeUsername(typed)
        if text.isEmpty { return logins }
        let names = logins.map { normalizeUsername($0.username) }
        let starts = logins.indices.filter { names[$0].hasPrefix(text) }
        return (starts + logins.indices.filter { !names[$0].hasPrefix(text) && names[$0].contains(text) }).map { logins[$0] }
    }

    /// The entry to fill in. There can be several for a name, like one for x.com and one for twitter.com, and some
    /// have no password. Apple also returns names that only start the same.
    static func pickEntry(_ entries: [[String: Any]], username: String, host: String) -> [String: Any]? {
        func rank(_ entry: [String: Any]) -> Int {
            let isSame = normalizeUsername(entry["USR"] as? String ?? "") == normalizeUsername(username)
            let isHere = (entry["sites"] as? [String] ?? []).contains { host == $0.lowercased() || host.hasSuffix("." + $0.lowercased()) }
            return (isSame ? 0 : 2) + (isHere ? 0 : 1)
        }
        let usable = entries.filter { !($0["PWD"] as? String ?? "").isEmpty }
        let best = usable.enumerated().min { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }?.element
        // Someone else's password is worse than none.
        return best.flatMap { rank($0) < 2 ? $0 : nil }
    }

    static func orderByMRU(_ logins: [SavedLogin], mru: [String]) -> [SavedLogin] {
        guard !mru.isEmpty else { return logins }
        let indexed = logins.enumerated().map { (idx: $0.offset, login: $0.element) }
        return indexed.sorted { a, b in
            let ra = mru.firstIndex(of: a.login.username.lowercased()) ?? Int.max
            let rb = mru.firstIndex(of: b.login.username.lowercased()) ?? Int.max
            if ra != rb { return ra < rb }
            return a.idx < b.idx
        }.map(\.login)
    }

    static func pickSaveTarget(host: String, existing: [String], detected: String, generated: Bool, newPwCtx: Bool, mru: [String]) -> String? {
        if !detected.isEmpty, let matched = existing.first(where: { $0.lowercased() == detected.lowercased() }) {
            return (generated || newPwCtx) ? matched : nil
        }
        if !detected.isEmpty { return detected }
        if newPwCtx && !existing.isEmpty {
            let ordered = orderByMRU(existing.map { SavedLogin(username: $0, sites: []) }, mru: mru)
            return ordered.first?.username
        }
        if generated { return "" }
        return nil
    }
}

enum PasswordsClientError: Error, LocalizedError {
    case notConnected
    case notUnlocked
    case timedOut
    case incorrectPin
    case disconnected(String)
    case protocolError(String)

    var errorDescription: String? {
        switch self {
        case .notConnected: return "Not connected to Apple Passwords."
        case .notUnlocked: return "Apple Passwords is locked."
        case .timedOut: return "Timed out waiting for Apple Passwords."
        case .incorrectPin: return "Incorrect code."
        case .disconnected(let detail): return detail.isEmpty ? "Apple Passwords helper disconnected." : detail
        case .protocolError(let detail): return detail
        }
    }
}

final class PasswordsClient {
    private enum Command: Int {
        case end = 0
        case handshake = 2
        case getLoginNames = 4
        case getPassword = 5
        case setPassword = 6
        case passwordsDisabled = 9
        case reloginNeeded = 10
        case getCapabilities = 14
        case codeAvailable = 15
        case getCodes = 16
        case useCode = 17
        case cancelPairing = 19
    }

    private enum Action: Int {
        case update = 1
        case search = 2
        case addNew = 3
        case maybeAdd = 4
        case ghostSearch = 5
    }

    private struct PendingSave {
        let host: String
        let url: String
        let tabId: Int
        let detected: String
        let password: String
        let generated: Bool
        let newPwCtx: Bool
        let queuedAt: Date
    }

    private struct CachedPassword {
        let cred: FilledCredential
        let at: Date
    }

    private static let log = Logger(subsystem: "com.radiantweaks", category: "passwords")
    private static let pwCacheTTL: TimeInterval = 120
    private static let pendingSaveTTL: TimeInterval = 600
    private static let maxFrameBytes: UInt32 = 1 << 20
    /// macOS doesn't take a code after this.
    private static let challengeTTL: TimeInterval = 180
    /// How long to wait for a list, and then for an answer that's late. Shorter in tests.
    var queryTimeout: TimeInterval = 5
    var lateTimeout: TimeInterval = 20

    private let helperPathProvider: () -> String
    private let queue = DispatchQueue(label: "com.radiantweaks.passwords", qos: .userInitiated)
    private let lock = NSLock()

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var session: SRPSession?
    private var capabilities: [String: Any] = [:]
    // Answers only say which command they're for. So there's one request of each at a time, and after one that took too
    // long, the next waits until its answer is out of the way. Otherwise a site could get the logins of another.
    private var waiters: [Int: (Result<[String: Any], Error>) -> Void] = [:]
    private var late: [Int: UUID] = [:]
    private var waiting: [Int: [(send: () -> Void, fail: (Error) -> Void)]] = [:]
    private var connectWaiters: [(Result<Void, Error>) -> Void] = []
    private var isConnecting = false
    private var serialQueue: [(@escaping () -> Void) -> Void] = []
    private var serialBusy = false

    private var _state: PasswordsState = .disconnected
    private var _challengedAt: Date?
    var onStateChange: ((PasswordsState) -> Void)?
    /// Asks which account a new password is for, when the page doesn't say and there's more than one. "" is another one.
    var chooseAccount: ((_ host: String, _ usernames: [String], _ chosen: @escaping (String) -> Void) -> Void)?

    /// A code has come in, like in Messages.
    var onNewCode: (() -> Void)?

    private var mruByHost: [String: [String]] = [:]
    private var pwCache: [String: CachedPassword] = [:]
    private var pendingSaves: [PendingSave] = []
    private var pruneTimer: DispatchSourceTimer?

    init(helperPathProvider: @escaping () -> String) {
        self.helperPathProvider = helperPathProvider
    }

    var state: PasswordsState {
        lock.lock()
        defer { lock.unlock() }
        return _state
    }

    var isReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _state == .unlocked
    }

    var hasPendingChallenge: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _challengedAt.map { Date().timeIntervalSince($0) < Self.challengeTTL } ?? false
    }

    private func setChallenged(_ challenged: Bool) {
        lock.lock()
        _challengedAt = challenged ? Date() : nil
        lock.unlock()
    }

    /// Forgets the session, and answers whoever is waiting. macOS locks it now and then.
    private func lockSession() {
        session?.resetHandshake()
        setChallenged(false)
        setState(.needsPin)
        failAll(PasswordsClientError.notUnlocked)
    }

    private func failAll(_ error: Error) {
        let (asked, queued) = (waiters, waiting)
        waiters.removeAll()
        waiting.removeAll()
        for callback in asked.values { callback(.failure(error)) }
        for request in queued.values.joined() { request.fail(error) }
    }

    private func setState(_ next: PasswordsState) {
        lock.lock()
        let changed = _state != next
        _state = next
        if next != .unlocked { pwCache.removeAll() }
        lock.unlock()
        if changed {
            DispatchQueue.main.async { [weak self] in self?.onStateChange?(next) }
        }
    }

    // MARK: Connection lifecycle

    func connect(completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.process != nil && self.session != nil {
                completion(.success(()))
                return
            }
            self.connectWaiters.append(completion)
            if self.isConnecting { return }
            self.isConnecting = true
            self.setState(.connecting)
            self.startProcess()
        }
    }

    func disconnect() {
        queue.async { [weak self] in
            self?.teardownLocked(newState: .disconnected, error: PasswordsClientError.disconnected("Disconnected."))
        }
    }

    func clearCache() {
        lock.lock()
        pwCache.removeAll()
        lock.unlock()
    }

    private func startProcess() {
        let helperPath = ProcessInfo.processInfo.environment["RADIAN_PASSWORDS_HELPER"] ?? helperPathProvider()
        guard FileManager.default.isExecutableFile(atPath: helperPath) else {
            finishConnect(.failure(PasswordsClientError.disconnected("Apple Passwords helper binary is missing.")), unavailable: "Apple Passwords helper binary is missing.")
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: helperPath)
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            finishConnect(.failure(error), unavailable: error.localizedDescription)
            return
        }

        process = proc
        stdinHandle = inPipe.fileHandleForWriting

        // Background reader thread for length-prefixed native messaging frames.
        let readFd = outPipe.fileHandleForReading.fileDescriptor
        let errHandle = errPipe.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.readLoop(fd: readFd, process: proc, stderrHandle: errHandle)
        }

        sendCommand(.getCapabilities, body: [:], timeout: 25.0) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                self.teardownLocked(newState: .unavailable(error.localizedDescription), error: error)
                self.finishConnect(.failure(error), unavailable: error.localizedDescription)
            case .success(let reply):
                let caps = reply["capabilities"] as? [String: Any] ?? [:]
                if let ver = caps["secretSessionVersion"] as? Int, ver != 1 {
                    let err = PasswordsClientError.protocolError("Unsupported Apple Passwords protocol version \(ver).")
                    self.teardownLocked(newState: .unavailable(err.localizedDescription), error: err)
                    self.finishConnect(.failure(err), unavailable: err.localizedDescription)
                    return
                }
                self.capabilities = caps
                let useBase64 = (caps["shouldUseBase64"] as? Bool) ?? false
                self.session = SRPSession(shouldUseBase64: useBase64)
                self.setState(.needsPin)
                self.finishConnect(.success(()), unavailable: nil)
            }
        }
    }

    private func finishConnect(_ result: Result<Void, Error>, unavailable: String?) {
        isConnecting = false
        if let unavailable { setState(.unavailable(unavailable)) }
        let pending = connectWaiters
        connectWaiters.removeAll()
        for cb in pending { cb(result) }
    }

    private func teardownLocked(newState: PasswordsState, error: Error) {
        if let handle = stdinHandle {
            if let data = encodeFrame(["cmd": Command.end.rawValue]) {
                try? handle.write(contentsOf: data)
            }
            try? handle.close()
        }
        stdinHandle = nil
        if let proc = process {
            if proc.isRunning { proc.terminate() }
        }
        process = nil
        session = nil
        setChallenged(false)
        late.removeAll()
        serialQueue.removeAll()
        serialBusy = false
        // First, so nobody asks again.
        setState(newState)
        failAll(error)
    }

    private func enqueueSerialized(_ work: @escaping (@escaping () -> Void) -> Void) {
        serialQueue.append(work)
        drainSerialized()
    }

    private func drainSerialized() {
        guard !serialBusy, !serialQueue.isEmpty else { return }
        serialBusy = true
        let next = serialQueue.removeFirst()
        next { [weak self] in
            guard let self else { return }
            self.queue.async {
                self.serialBusy = false
                self.drainSerialized()
            }
        }
    }

    // MARK: Native messaging I/O

    private func encodeFrame(_ message: [String: Any]) -> Data? {
        guard let payload = try? JSONSerialization.data(withJSONObject: message, options: []),
              payload.count <= Int(Self.maxFrameBytes) else { return nil }
        var len = UInt32(payload.count).littleEndian
        var frame = Data(bytes: &len, count: 4)
        frame.append(payload)
        return frame
    }

    private func sendCommand(_ cmd: Command, body: [String: Any], timeout: TimeInterval?, completion: @escaping (Result<[String: Any], Error>) -> Void) {
        guard let handle = stdinHandle else {
            completion(.failure(PasswordsClientError.notConnected))
            return
        }
        if waiters[cmd.rawValue] != nil || late[cmd.rawValue] != nil {
            waiting[cmd.rawValue, default: []].append((
                { [weak self] in self?.sendCommand(cmd, body: body, timeout: timeout, completion: completion) },
                { completion(.failure($0)) }
            ))
            return
        }
        var msg = body
        msg["cmd"] = cmd.rawValue
        guard let frame = encodeFrame(msg) else {
            completion(.failure(PasswordsClientError.protocolError("Failed to encode native message.")))
            return
        }

        var timer: DispatchWorkItem?
        if let timeout {
            let item = DispatchWorkItem { [weak self] in
                guard let self, let cb = self.waiters.removeValue(forKey: cmd.rawValue) else { return }
                // Saving mostly isn't answered at all.
                if cmd == .setPassword { self.sendNext(cmd.rawValue) } else { self.expectLate(cmd.rawValue) }
                cb(.failure(PasswordsClientError.timedOut))
            }
            timer = item
            queue.asyncAfter(deadline: .now() + timeout, execute: item)
        }

        waiters[cmd.rawValue] = { result in
            timer?.cancel()
            completion(result)
        }

        do {
            try handle.write(contentsOf: frame)
        } catch {
            timer?.cancel()
            waiters.removeValue(forKey: cmd.rawValue)
            completion(.failure(error))
        }
    }

    private func expectLate(_ cmd: Int) {
        let token = UUID()
        late[cmd] = token
        queue.asyncAfter(deadline: .now() + lateTimeout) { [weak self] in
            guard let self, self.late[cmd] == token else { return }
            self.teardownLocked(newState: .disconnected, error: PasswordsClientError.timedOut)
        }
    }

    private func sendNext(_ cmd: Int) {
        guard waiting[cmd]?.isEmpty == false else { return }
        waiting[cmd]!.removeFirst().send()
    }

    private static func readExact(fd: Int32, count: Int) -> Data? {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let n = data.withUnsafeMutableBytes { buf -> Int in
                Darwin.read(fd, buf.baseAddress!.advanced(by: offset), count - offset)
            }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            offset += n
        }
        return data
    }

    private func readLoop(fd: Int32, process proc: Process, stderrHandle: FileHandle) {
        while true {
            guard let hdr = Self.readExact(fd: fd, count: 4) else { break }
            let length = hdr.withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
            if length == 0 || length > Self.maxFrameBytes { break }
            guard let body = Self.readExact(fd: fd, count: Int(length)) else { break }
            guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { continue }
            queue.async { [weak self] in
                guard let self, self.process === proc else { return }
                self.handleIncoming(json)
            }
        }
        let errData = (try? stderrHandle.readToEnd()) ?? Data()
        let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        queue.async { [weak self] in
            guard let self, self.process === proc else { return }
            let err = PasswordsClientError.disconnected(errText.isEmpty ? "Apple Passwords helper closed." : errText)
            self.teardownLocked(newState: .disconnected, error: err)
            if self.isConnecting {
                self.finishConnect(.failure(err), unavailable: errText.isEmpty ? nil : errText)
            }
        }
    }

    private func handleIncoming(_ message: [String: Any]) {
        guard let cmd = message["cmd"] as? Int else { return }
        if late.removeValue(forKey: cmd) != nil {
            sendNext(cmd)
        } else if let waiter = waiters.removeValue(forKey: cmd) {
            waiter(.success(message))
            sendNext(cmd)
        }
        if cmd == Command.codeAvailable.rawValue { DispatchQueue.main.async { [weak self] in self?.onNewCode?() } }
        if cmd == Command.passwordsDisabled.rawValue || cmd == Command.reloginNeeded.rawValue {
            lockSession()
        }
    }

    // MARK: SRP-6a handshake

    func requestChallenge(completion: @escaping (Result<Void, Error>) -> Void) {
        connect { [weak self] connResult in
            guard let self else { return }
            switch connResult {
            case .failure(let err):
                completion(.failure(err))
            case .success:
                self.queue.async { self.requestChallengeLocked(completion: completion) }
            }
        }
    }

    /// Someone closed the window for the code, so macOS can close the one that shows it.
    func cancelChallenge() {
        queue.async { [weak self] in
            guard let self, self.hasPendingChallenge, !self.isReady, let frame = self.encodeFrame(["cmd": Command.cancelPairing.rawValue]) else { return }
            try? self.stdinHandle?.write(contentsOf: frame)
            self.lockSession()
        }
    }

    private func requestChallengeLocked(completion: @escaping (Result<Void, Error>) -> Void) {
        guard let used = self.session else { return completion(.failure(PasswordsClientError.notConnected)) }
        // A new key and name for each code, so an answer about the last one can't pass for this one's.
        let session = SRPSession(shouldUseBase64: used.shouldUseBase64)
        self.session = session
        setChallenged(false)
        let pakeObj: [String: Any] = [
            "TID": session.username,
            "MSG": 0,  // ClientKeyExchange
            "A": session.serialize(session.clientPublicKey.bigEndianBytes()),
            "VER": "1.0",
            "PROTO": [1],  // SRPWithRFCVerification
        ]
        guard let pakeData = try? JSONSerialization.data(withJSONObject: pakeObj) else {
            return completion(.failure(PasswordsClientError.protocolError("Failed to encode challenge.")))
        }
        let body: [String: Any] = [
            "msg": [
                "QID": "m0",
                "PAKE": pakeData.base64EncodedString(),
                "HSTBRSR": "Chrome",
            ]
        ]
        sendCommand(.handshake, body: body, timeout: 8.0) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let err):
                completion(.failure(err))
            case .success(let reply):
                guard let payload = reply["payload"] as? [String: Any],
                      let pakeB64 = payload["PAKE"] as? String,
                      let raw = Data(base64Encoded: pakeB64),
                      let pake = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else {
                    return completion(.failure(PasswordsClientError.protocolError("Malformed server challenge.")))
                }
                if let errCode = pake["ErrCode"] as? Int, errCode != 0 {
                    return completion(.failure(PasswordsClientError.protocolError("Server hello error \(errCode).")))
                }
                guard (pake["TID"] as? String) == session.username,
                      let msgVal = pake["MSG"], "\(msgVal)" == "1",
                      (pake["PROTO"] as? Int) == 1,
                      let bStr = pake["B"] as? String, let sStr = pake["s"] as? String,
                      let bData = session.deserialize(bStr), let sData = session.deserialize(sStr) else {
                    return completion(.failure(PasswordsClientError.protocolError("Invalid server key exchange.")))
                }
                do {
                    try session.setServerPublicKey(BigUInt(bigEndianBytes: bData), salt: BigUInt(bigEndianBytes: sData))
                    self.setChallenged(true)
                    self.setState(.needsPin)
                    completion(.success(()))
                } catch {
                    completion(.failure(error))
                }
            }
        }
    }

    func verifyPin(_ pin: String, completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            guard let session = self.session else { return completion(.failure(PasswordsClientError.notConnected)) }
            guard session.hasChallenge, self.hasPendingChallenge else {
                self.requestChallengeLocked { res in
                    switch res {
                    case .success:
                        completion(.failure(PasswordsClientError.protocolError("A fresh code was shown on your Mac. Enter that code.")))
                    case .failure(let err):
                        completion(.failure(err))
                    }
                }
                return
            }
            do {
                try session.deriveSharedKey(pin: pin)
                let m = try session.computeM()
                self.setChallenged(false)  // each code works once
                let pakeObj: [String: Any] = [
                    "TID": session.username,
                    "MSG": 2,  // ClientVerification
                    "M": session.serialize(m, prefix: false),
                ]
                let pakeData = try JSONSerialization.data(withJSONObject: pakeObj)
                let body: [String: Any] = [
                    "msg": [
                        "QID": "m2",
                        "PAKE": pakeData.base64EncodedString(),
                    ]
                ]
                self.sendCommand(.handshake, body: body, timeout: 8.0) { [weak self] result in
                    guard let self else { return }
                    switch result {
                    case .failure(let err):
                        session.resetHandshake()
                        completion(.failure(err))
                    case .success(let reply):
                        guard let payload = reply["payload"] as? [String: Any],
                              let pakeB64 = payload["PAKE"] as? String,
                              let raw = Data(base64Encoded: pakeB64),
                              let pake = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else {
                            session.resetHandshake()
                            return completion(.failure(PasswordsClientError.protocolError("Malformed verification reply.")))
                        }
                        if let errCode = pake["ErrCode"] as? Int, errCode != 0 {
                            session.resetHandshake()
                            return completion(.failure(errCode == 1 ? PasswordsClientError.incorrectPin : PasswordsClientError.protocolError("Verification error \(errCode).")))
                        }
                        guard (pake["TID"] as? String) == session.username,
                              let msgVal = pake["MSG"], "\(msgVal)" == "3",
                              let hamkStr = pake["HAMK"] as? String,
                              let serverHAMK = session.deserialize(hamkStr),
                              let expectedHAMK = try? session.computeHAMK(m: m),
                              SRPSession.constantTimeEqual(serverHAMK, expectedHAMK) else {
                            session.resetHandshake()
                            return completion(.failure(PasswordsClientError.protocolError("Server verification mismatch.")))
                        }
                        self.setState(.unlocked)
                        completion(.success(()))
                        self.flushPendingSavesLocked()
                    }
                }
            } catch {
                session.resetHandshake()
                completion(.failure(error))
            }
        }
    }

    // MARK: Encrypted queries (serialized on queue)

    private func encryptedQuery(cmd: Command, qid: String, tabId: Int, hostname: String, payloadBody: [String: Any], timeout: TimeInterval?, completion: @escaping (Result<[String: Any], Error>) -> Void) {
        guard let session, session.isUnlocked, state == .unlocked else {
            return completion(.failure(PasswordsClientError.notUnlocked))
        }
        do {
            let encrypted = try session.encrypt(payloadBody)
            let smsgObj: [String: Any] = ["TID": session.username, "SDATA": session.serialize(encrypted)]
            let smsgData = try JSONSerialization.data(withJSONObject: smsgObj)
            let smsgStr = String(data: smsgData, encoding: .utf8) ?? "{}"
            let body: [String: Any] = [
                "tabId": tabId,
                "frameId": 0,
                "url": hostname,
                "payload": [
                    "QID": qid,
                    "SMSG": smsgStr,
                ],
            ]
            sendCommand(cmd, body: body, timeout: timeout) { result in
                switch result {
                case .failure(let err):
                    completion(.failure(err))
                case .success(let reply):
                    guard let payload = reply["payload"] as? [String: Any] else {
                        return completion(.failure(PasswordsClientError.protocolError("Missing response payload.")))
                    }
                    let smsg: [String: Any]?
                    if let dict = payload["SMSG"] as? [String: Any] {
                        smsg = dict
                    } else if let str = payload["SMSG"] as? String, let data = str.data(using: .utf8) {
                        smsg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    } else {
                        smsg = nil
                    }
                    guard let smsg, (smsg["TID"] as? String) == session.username,
                          let sdataStr = smsg["SDATA"] as? String,
                          let raw = session.deserialize(sdataStr),
                          let decrypted = try? session.decrypt(raw) else {
                        return completion(.failure(PasswordsClientError.protocolError("Failed to decrypt response.")))
                    }
                    completion(.success(decrypted))
                }
            }
        } catch {
            completion(.failure(error))
        }
    }

    func getLoginNames(tabId: Int, url: String, completion: @escaping (Result<[SavedLogin], Error>) -> Void) {
        guard let hostname = PasswordsHelperLogic.host(of: url) else { return completion(.success([])) }
        queue.async { [weak self] in
            guard let self else { return }
            self.enqueueSerialized { done in
                self.encryptedQuery(cmd: .getLoginNames, qid: "CmdGetLoginNames4URL", tabId: tabId, hostname: hostname, payloadBody: ["ACT": Action.ghostSearch.rawValue, "URL": hostname], timeout: self.queryTimeout) { result in
                    defer { done() }
                    switch result {
                    case .failure(let err):
                        completion(.failure(err))
                    case .success(let res):
                        let status = res["STATUS"] as? Int ?? -1
                        if status == 3 { return completion(.success([])) }  // NoResults
                        if status == 9 {  // InvalidSession
                            self.lockSession()
                            return completion(.failure(PasswordsClientError.notUnlocked))
                        }
                        guard status == 0 else {
                            return completion(.failure(PasswordsClientError.protocolError("Query failed (status \(status)).")))
                        }
                        let entries = res["Entries"] as? [[String: Any]] ?? []
                        let logins = entries.map { entry in
                            SavedLogin(username: entry["USR"] as? String ?? "", sites: entry["sites"] as? [String] ?? [])
                        }
                        let ordered = PasswordsHelperLogic.uniqueByUsername(PasswordsHelperLogic.orderByMRU(logins, mru: self.mruByHost[hostname] ?? []))
                        completion(.success(ordered))
                    }
                }
            }
        }
    }

    func getPassword(tabId: Int, url: String, username: String, bypassCache: Bool = false, completion: @escaping (Result<FilledCredential?, Error>) -> Void) {
        guard let hostname = PasswordsHelperLogic.host(of: url) else { return completion(.success(nil)) }
        if !bypassCache, let cached = cachedPassword(host: hostname, username: username) {
            return completion(.success(cached))
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.enqueueSerialized { done in
                // No timeout: macOS may present a Touch ID / Apple Watch prompt.
                self.encryptedQuery(cmd: .getPassword, qid: "CmdGetPassword4LoginName", tabId: tabId, hostname: hostname, payloadBody: ["ACT": Action.search.rawValue, "URL": hostname, "USR": username], timeout: nil) { result in
                    defer { done() }
                    switch result {
                    case .failure(let err):
                        completion(.failure(err))
                    case .success(let res):
                        let status = res["STATUS"] as? Int ?? -1
                        if status == 3 { return completion(.success(nil)) }
                        if status == 9 {
                            self.lockSession()
                            return completion(.failure(PasswordsClientError.notUnlocked))
                        }
                        guard status == 0 else {
                            return completion(.failure(PasswordsClientError.protocolError("Password query failed (status \(status)).")))
                        }
                        let entries = res["Entries"] as? [[String: Any]] ?? []
                        guard let entry = PasswordsHelperLogic.pickEntry(entries, username: username, host: hostname),
                              let pwd = entry["PWD"] as? String else {
                            Self.log.notice("No password in \(entries.count) entries, which have \(Set(entries.flatMap(\.keys)).sorted().joined(separator: " "), privacy: .public)")
                            return completion(.success(nil))
                        }
                        let cred = FilledCredential(username: entry["USR"] as? String ?? username, password: pwd, sites: entry["sites"] as? [String] ?? [])
                        self.storeCachedPassword(host: hostname, cred: cred)
                        self.recordMRU(host: hostname, username: cred.username)
                        completion(.success(cred))
                    }
                }
            }
        }
    }

    /// Someone signs in with this one, so it goes first next time.
    func prefer(username: String, on url: String) {
        guard let host = PasswordsHelperLogic.host(of: url) else { return }
        queue.async { [weak self] in self?.recordMRU(host: host, username: username) }
    }

    // MARK: Codes

    /// The codes that fit a page. The first URL is the frame that wants one, and the rest are the ones around it.
    func getCodes(tabId: Int, urls: [String], completion: @escaping (Result<[SavedCode], Error>) -> Void) {
        queryCodes(.getCodes, "CmdGetOneTimeCodes", .ghostSearch, tabId: tabId, urls: urls, username: "", timeout: queryTimeout, completion: completion)
    }

    /// What to type for one of those. macOS can ask for Touch ID first, so this can take a while.
    func currentCode(_ code: SavedCode, tabId: Int, urls: [String], completion: @escaping (Result<String?, Error>) -> Void) {
        guard code.isGenerated else { return completion(.success(code.code)) }
        queryCodes(.useCode, "CmdDidFillOneTimeCode", .search, tabId: tabId, urls: urls, username: code.username, timeout: nil) { result in
            completion(result.map { codes in
                let fresh = codes.first { $0.isGenerated && $0.username == code.username } ?? (codes.count == 1 ? codes[0] : nil)
                return [fresh?.code, code.code].compactMap { $0 }.first { !$0.isEmpty }
            })
        }
    }

    private func queryCodes(_ command: Command, _ name: String, _ action: Action, tabId: Int, urls: [String], username: String, timeout: TimeInterval?,
                            completion: @escaping (Result<[SavedCode], Error>) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            guard self.isReady else { return completion(.failure(PasswordsClientError.notUnlocked)) }
            guard self.capabilities["canFillOneTimeCodes"] as? Bool == true else { return completion(.success([])) }
            var body: [String: Any] = ["ACT": action.rawValue, "TYPE": "oneTimeCodes", "frameURLs": urls]
            if !username.isEmpty { body["username"] = username }
            self.enqueueSerialized { done in
                self.encryptedQuery(cmd: command, qid: name, tabId: tabId, hostname: urls.first.flatMap(PasswordsHelperLogic.host) ?? "", payloadBody: body, timeout: timeout) { result in
                    defer { done() }
                    completion(result.flatMap { reply in
                        switch reply["STATUS"] as? Int ?? -1 {
                        case 0: return .success((reply["Entries"] as? [[String: Any]] ?? []).compactMap(SavedCode.init))
                        case 3: return .success([])
                        case let status: return .failure(PasswordsClientError.protocolError("Apple Passwords gave no code (status \(status))."))
                        }
                    })
                }
            }
        }
    }

    func resolveAndSave(tabId: Int, url: String, detectedUsername: String, password: String, generated: Bool, newPwCtx: Bool) {
        guard PasswordsHelperLogic.isSupportedCredentialURL(url), let hostname = PasswordsHelperLogic.host(of: url), !password.isEmpty else { return }
        queue.async { [weak self] in
            guard let self else { return }
            if !self.isReady {
                if generated || newPwCtx {
                    self.queuePendingSaveLocked(PendingSave(host: hostname, url: url, tabId: tabId, detected: detectedUsername, password: password, generated: generated, newPwCtx: newPwCtx, queuedAt: Date()))
                }
                return
            }
            self.performSaveLocked(host: hostname, url: url, tabId: tabId, detected: detectedUsername, password: password, generated: generated, newPwCtx: newPwCtx)
        }
    }

    private func performSaveLocked(host: String, url: String, tabId: Int, detected: String, password: String, generated: Bool, newPwCtx: Bool) {
        enqueueSerialized { [weak self] done in
            guard let self else { return done() }
            self.encryptedQuery(cmd: .getLoginNames, qid: "CmdGetLoginNames4URL", tabId: tabId, hostname: host, payloadBody: ["ACT": Action.ghostSearch.rawValue, "URL": host], timeout: self.queryTimeout) { [weak self] res in
                guard let self else { return done() }
                var existing: [String] = []
                if case .success(let dict) = res, (dict["STATUS"] as? Int) == 0, let entries = dict["Entries"] as? [[String: Any]] {
                    existing = entries.compactMap { $0["USR"] as? String }.filter { !$0.isEmpty }
                }
                let accounts = PasswordsHelperLogic.uniqueByUsername(existing.map { SavedLogin(username: $0, sites: []) }).map(\.username)
                if detected.isEmpty, newPwCtx, accounts.count > 1, let choose = self.chooseAccount {
                    done()
                    DispatchQueue.main.async { [weak self] in
                        choose(host, accounts) { [weak self] username in
                            self?.queue.async {
                                self?.enqueueSerialized { [weak self] done in
                                    guard let self else { return done() }
                                    self.sendSaveLocked(tabId: tabId, hostname: host, username: username, password: password, completion: done)
                                }
                            }
                        }
                    }
                    return
                }
                guard let target = PasswordsHelperLogic.pickSaveTarget(host: host, existing: existing, detected: detected, generated: generated, newPwCtx: newPwCtx, mru: self.mruByHost[host] ?? []) else {
                    return done()
                }
                self.sendSaveLocked(tabId: tabId, hostname: host, username: target, password: password, completion: done)
            }
        }
    }

    private func sendSaveLocked(tabId: Int, hostname: String, username: String, password: String, completion: @escaping () -> Void) {
        guard let session, session.isUnlocked else { return completion() }
        let payloadBody: [String: Any] = [
            "ACT": Action.maybeAdd.rawValue,
            "URL": "",
            "USR": "",
            "PWD": "",
            "NURL": hostname,
            "NUSR": username,
            "NPWD": password,
        ]
        guard let encrypted = try? session.encrypt(payloadBody),
              let smsgData = try? JSONSerialization.data(withJSONObject: ["TID": session.username, "SDATA": session.serialize(encrypted)]),
              let smsgStr = String(data: smsgData, encoding: .utf8) else { return completion() }
        let body: [String: Any] = [
            "tabId": tabId,
            "frameId": 0,
            "payload": [
                "QID": "CmdNewAccount4URL",
                "SMSG": smsgStr,
            ],
        ]
        // Native save sheet handles confirmation; empty or slow ack is expected.
        sendCommand(.setPassword, body: body, timeout: 3.0) { _ in completion() }
    }

    // MARK: MRU, short-lived password cache, and volatile pending saves

    private func recordMRU(host: String, username: String) {
        guard !host.isEmpty, !username.isEmpty else { return }
        let lower = username.lowercased()
        var arr = (mruByHost[host] ?? []).filter { $0 != lower }
        arr.insert(lower, at: 0)
        if arr.count > 10 { arr = Array(arr.prefix(10)) }
        mruByHost[host] = arr
    }

    private func cacheKey(host: String, username: String) -> String { "\(host)\n\(username.lowercased())" }

    private func cachedPassword(host: String, username: String) -> FilledCredential? {
        lock.lock()
        defer { lock.unlock() }
        let key = cacheKey(host: host, username: username)
        guard let hit = pwCache[key] else { return nil }
        if Date().timeIntervalSince(hit.at) >= Self.pwCacheTTL {
            pwCache.removeValue(forKey: key)
            return nil
        }
        return hit.cred
    }

    private func storeCachedPassword(host: String, cred: FilledCredential) {
        guard !host.isEmpty, !cred.username.isEmpty else { return }
        lock.lock()
        pwCache[cacheKey(host: host, username: cred.username)] = CachedPassword(cred: cred, at: Date())
        lock.unlock()
        schedulePrune()
    }

    private func queuePendingSaveLocked(_ save: PendingSave) {
        prunePendingSavesLocked()
        let key = "\(save.host) \(save.detected.lowercased())"
        pendingSaves.removeAll { "\($0.host) \($0.detected.lowercased())" == key }
        pendingSaves.append(save)
        if pendingSaves.count > 10 { pendingSaves.removeFirst(pendingSaves.count - 10) }
        schedulePrune()
    }

    private func prunePendingSavesLocked() {
        let now = Date()
        pendingSaves.removeAll { now.timeIntervalSince($0.queuedAt) >= Self.pendingSaveTTL }
    }

    private func flushPendingSavesLocked() {
        prunePendingSavesLocked()
        guard isReady, !pendingSaves.isEmpty else { return }
        let batch = pendingSaves
        pendingSaves.removeAll()
        for item in batch {
            performSaveLocked(host: item.host, url: item.url, tabId: item.tabId, detected: item.detected, password: item.password, generated: item.generated, newPwCtx: item.newPwCtx)
        }
    }

    private func schedulePrune() {
        queue.async { [weak self] in
            guard let self else { return }
            self.pruneTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 60)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let now = Date()
                self.lock.lock()
                self.pwCache = self.pwCache.filter { now.timeIntervalSince($0.value.at) < Self.pwCacheTTL }
                let hasCache = !self.pwCache.isEmpty
                self.lock.unlock()
                self.prunePendingSavesLocked()
                if hasCache || !self.pendingSaves.isEmpty { self.schedulePrune() }
            }
            self.pruneTimer = timer
            timer.resume()
        }
    }
}
