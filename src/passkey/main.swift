// safari-passkey makes one passkey request in another browser for the Passkeys tweak. The request is a line of JSON
// on standard input, which stays open for as long as the answer is wanted. The answer is JSON on standard output.
//
// It uses any browser made from Chromium that Apple has approved, and Safari if there's none. It's named after Safari because
// versions of radianpatch that people have don't install a release without a file of that name.
import AppKit
import MachO

struct Request {
    let json, kind, origin: String
    let center: CGPoint

    init?(_ line: String?) {
        guard let line, let value = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              let kind = value["kind"] as? String, ["get", "create"].contains(kind), value["publicKey"] is [String: Any],
              let origin = value["origin"] as? String, let url = URL(string: origin), url.host != nil, ["https", "http"].contains(url.scheme),
              let center = value["center"] as? [Double], center.count == 2 else { return nil }
        (self.json, self.kind, self.origin, self.center) = (line, kind, origin, CGPoint(x: center[0], y: center[1]))
    }

    /// What makes the request in a page of the site.
    func script(keepsNothing: Bool = false) -> String {
        embedded("__request_js").replacingOccurrences(of: "REQUEST", with: "\(json), \(keepsNothing)")
    }
}

enum Problem: Error {
    case missing(String)        // something people have to turn on: automation or javascript
    case failed(String)
    case unusable               // this browser, but maybe not the next
    case closed                 // the window, by someone who doesn't want to sign in
    case script(Int, String)
}

/// As wide as the prompt, which hangs below the title bar and covers the rest.
let size = (width: 486.0, height: 100.0)

nonisolated(unsafe) var cancelled = false

func pause(_ seconds: Double) throws {
    RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds))
    if cancelled { throw Problem.failed("Cancelled.") }
}

func wait(_ seconds: Double, or problem: Problem, until ready: () throws -> Bool) throws {
    let end = Date(timeIntervalSinceNow: seconds)
    while try !ready() {
        if Date() > end { throw problem }
        try pause(0.05)
    }
}

func embedded(_ section: String) -> String {
    var size: UInt = 0
    let start = getsectiondata(#dsohandle.assumingMemoryBound(to: mach_header_64.self), "__TEXT", section, &size)
    return String(decoding: UnsafeBufferPointer(start: start, count: Int(size)), as: UTF8.self)
}

/// macOS holds Radian responsible for what it starts, and refuses to let it control Safari without asking,
/// because Radian isn't signed for that. So this starts itself over, responsible for itself. Chromium does the
/// same for the programs that extensions talk to.
func standAlone() {
    guard CommandLine.arguments.count == 1, let path = Bundle.main.executablePath else { return }
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETEXEC))  // in place of this process, not next to it
    guard disclaim(&attributes) else { return }
    var arguments = [strdup(path), strdup("--alone"), nil]
    posix_spawn(nil, path, nil, &attributes, &arguments, environ)
}

/// Makes a program responsible for itself, so macOS asks about it by its own name.
func disclaim(_ attributes: inout posix_spawnattr_t?) -> Bool {
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim") else { return false }
    return unsafeBitCast(symbol, to: (@convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32).self)(&attributes, 1) == 0
}

/// Apple only takes one request at a time from a browser. If the last one is still being cancelled, wait for that.
func waitForTurn() throws {
    let lock = open(NSTemporaryDirectory() + "com.radiantweaks.passkey", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard lock >= 0 else { return }
    try? wait(8, or: .closed) { flock(lock, LOCK_EX | LOCK_NB) == 0 }
    if cancelled { throw Problem.failed("Cancelled.") }
}

/// Radian may have quit by now.
func reply(_ answer: String) {
    try? FileHandle.standardOutput.write(contentsOf: Data(answer.utf8))
    try? FileHandle.standardOutput.close()  // Radian has the answer, so the page can go on
}

func reply(_ answer: () throws -> String) {
    func reply(_ name: String, _ value: Any) {
        if let data = try? JSONSerialization.data(withJSONObject: [name: value]) { RadianPasskey.reply(String(decoding: data, as: UTF8.self)) }
    }
    func refuse(_ message: String) { reply("error", ["name": "NotAllowedError", "message": message]) }
    do { RadianPasskey.reply(try answer()) }
    catch Problem.missing(let what) { reply("missing", what) }
    catch Problem.closed { refuse("The window was closed.") }
    catch Problem.failed(let message) { refuse(message) }
    catch Problem.script(let number, let message) { refuse("Safari: \(message) (\(number))") }
    catch { refuse(error.localizedDescription) }
}

if CommandLine.arguments.dropFirst().first == "--check" {
    print((Chromium.find().map(\.path) + ["Safari"]).joined(separator: "\n"))
    exit(0)
}
standAlone()
signal(SIGPIPE, SIG_IGN)
signal(SIGTERM) { _ in cancelled = true }  // macOS can stop this along with Radian, and there's cleaning up to do first
guard let request = Request(readLine()) else { exit(1) }
Thread.detachNewThread {
    while readLine() != nil {}
    cancelled = true
}

do { try waitForTurn() } catch { reply { throw error }; exit(0) }
for app in Chromium.find() {
    let browser = Chromium(app), answer = Result { try browser.ask(request) }
    if case .failure(Problem.unusable) = answer {
        browser.quit()
        if cancelled { exit(0) }
        continue
    }
    reply { try answer.get() }
    browser.quit()
    exit(0)
}
withSafari(request) { reply($0) }
