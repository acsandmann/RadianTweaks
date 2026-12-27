// Safari can always use passkeys. It has to be told what to do with AppleScript, which takes a permission and a
// setting, so this is for people who have no browser that Chromium.swift can use.
//
// Safari only shows a passkey prompt in a window that's visible and in front. So the site is loaded in a
// window behind Radian first. That one opens a small pop-up, and only the pop-up comes to the front.
import AppKit

let safariID = "com.apple.Safari"
var safari: NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: safariID).first { !$0.isTerminated } }

@discardableResult func tell(_ script: String) throws -> NSAppleEventDescriptor {
    var error: NSDictionary?
    let result = NSAppleScript(source: "tell application id \"\(safariID)\"\n\(script)\nend tell")?.executeAndReturnError(&error)
    guard let result, error == nil else {
        let number = error?[NSAppleScript.errorNumber] as? Int ?? 0
        if number == errAEEventNotPermitted { throw Problem.missing("automation") }
        throw Problem.script(number, error?[NSAppleScript.errorMessage] as? String ?? "")
    }
    return result
}

func quote(_ text: String) -> String {
    "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
}

struct Window {
    let id: Int32

    /// A window is found by something in its address or title, because opening one doesn't say which it is.
    init(_ name: String) throws {
        var found: Int32 = 0
        try wait(20, or: .failed("Safari didn't open a window.")) {
            found = (try? tell("""
                repeat with each in windows
                    try
                        if URL of current tab of each contains \(quote(name)) or name of each contains \(quote(name)) then return id of each
                    end try
                end repeat
                return 0
                """).int32Value) ?? 0
            if found == 0 { try tell("count windows") }  // for what's wrong, if it isn't that
            return found != 0
        }
        id = found
    }

    func run(_ script: String) throws -> String {
        do {
            return try tell("do JavaScript \(quote(script)) in current tab of window id \(id)").stringValue ?? ""
        } catch Problem.script(let number, let message) {
            if number == errAENoSuchObject { throw Problem.closed }
            if number == 8 || message.contains("Allow JavaScript from Apple Events") { throw Problem.missing("javascript") }
            throw Problem.script(number, message)
        }
    }

    func close() { _ = try? tell("close window id \(id)") }
}

func askSafari(_ request: Request) throws -> String {
    let name = "radiantweaks-" + UUID().uuidString
    // robots.txt is on the site, but isn't one of its pages.
    let address = "\(request.origin)/robots.txt#\(name)"
    if safari != nil {
        try tell("make new document with properties {URL:\(quote(address))}")
    } else {
        guard let url = URL(string: address), let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: safariID) else { throw Problem.failed("Safari can't be opened.") }
        let options = NSWorkspace.OpenConfiguration()
        options.activates = false
        options.addsToRecentItems = false
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: options)
    }

    let page = try Window(name)
    let popup: Window
    do {
        defer { page.close() }
        try wait(20, or: .failed("Safari couldn't open \(request.origin).")) {
            try page.run("document.readyState + location.origin") == "complete" + request.origin
        }
        _ = try page.run("open('', '', 'popup,width=\(size.width),height=\(size.height)').document.title = '\(name)-popup'")
        popup = try Window(name + "-popup")
    }
    defer { popup.close() }

    let left = Int(request.center.x - size.width / 2), top = Int(request.center.y - size.height)
    try tell("set bounds of window id \(popup.id) to {\(left), \(top), \(left + Int(size.width)), \(top + Int(size.height))}")
    safari?.activate()
    try wait(10, or: .failed("Safari didn't come to the front.")) { try popup.run("String(document.hasFocus())") == "true" }

    _ = try popup.run(request.script())
    var answer = ""
    try wait(5 * 60, or: .failed("The passkey request timed out.")) {
        try pause(0.1)
        answer = try popup.run("JSON.stringify(window.answer) || ''")
        return !answer.isEmpty
    }
    return answer
}

/// Asks, and leaves Safari as it was, unless someone has started using it.
func withSafari(_ request: Request, _ answered: (() throws -> String) -> Void) {
    let front = NSWorkspace.shared.frontmostApplication, wasOpen = safari != nil
    var permitted = true
    answered {
        do { return try askSafari(request) } catch Problem.missing(let what) {
            permitted = what != "automation"
            throw Problem.missing(what)
        }
    }
    if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == safariID { front?.activate() }
    guard !wasOpen, let safari else { return }
    // Without permission there's no closing just the window.
    guard permitted else { return _ = safari.terminate() }
    cancelled = false
    // Its windows take a moment to close.
    try? wait(2, or: .closed) { try tell("count windows").int32Value == 0 }
    if (try? tell("count windows").int32Value) == 0 {
        safari.terminate()
        try? wait(5, or: .closed) { safari.isTerminated }
    }
}
