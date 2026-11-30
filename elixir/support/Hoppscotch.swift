// Native macOS helper that operates the operator's signed-in self-hosted Hoppscotch tab in Google Chrome.
//
// Commands (driven by native_api_demo.py):
//   shot   stdin line 1: request spec JSON; stdout: {"id","width","height","web_top"}; then waits for the
//          stdin line "recording", clicks Send for real and prints {"status","markers","url","fresh"}.
//   share  stdin: request spec JSON; stdout: {"link"} copied through Hoppscotch's own Copy action.
//   links  stdin: {"origin","links"}; stdout: {"verified":[links]} only if every link is visible in the UI.
//   ocr    <image>; stdout: JSON list of {"text","x","y","width","height"} (normalized, top-left origin).
//
// Only Accessibility and CoreGraphics events are used: no browser JavaScript, DOM storage or cookies.
// Every step that cannot be proven from the accessibility tree fails closed with a reason on stderr.

import AppKit
import ApplicationServices
import Vision

struct Failure: Error { let reason: String }

let chromeBundle = "com.google.Chrome"
let urlEditorDescription = "Enter a URL or paste a cURL command"
let labelAttributes = ["AXTitle", "AXDescription", "AXValue", "AXHelp"]
let pressableRoles: Set<String> = ["AXButton", "AXRadioButton", "AXTab", "AXMenuItem", "AXLink", "AXPopUpButton"]

// MARK: Accessibility helpers

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func string(_ element: AXUIElement, _ name: String) -> String {
    (attribute(element, name) as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
}

func role(_ element: AXUIElement) -> String { string(element, "AXRole") }

func labels(_ element: AXUIElement) -> [String] {
    labelAttributes.map { string(element, $0) }.filter { !$0.isEmpty }
}

func frame(_ element: AXUIElement) -> CGRect? {
    guard let position = attribute(element, "AXPosition"), let size = attribute(element, "AXSize"),
          CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
    var point = CGPoint.zero
    var dimensions = CGSize.zero
    AXValueGetValue(position as! AXValue, .cgPoint, &point)
    AXValueGetValue(size as! AXValue, .cgSize, &dimensions)
    let rect = CGRect(origin: point, size: dimensions)
    return rect.width > 0 && rect.height > 0 ? rect : nil
}

func center(_ element: AXUIElement) throws -> CGPoint {
    guard let rect = frame(element) else { throw Failure(reason: "a control has no on-screen position") }
    return CGPoint(x: rect.midX, y: rect.midY)
}

/// Depth-first walk in document order; `enter` decides whether children of a node are visited.
func walk(_ root: AXUIElement, limit: Int = 40000, enter: (AXUIElement) -> Bool = { _ in true }) -> [AXUIElement] {
    var result: [AXUIElement] = []
    var stack: [(AXUIElement, Int)] = [(root, 0)]
    while let item = stack.popLast(), result.count < limit {
        result.append(item.0)
        guard item.1 < 64, item.1 == 0 || enter(item.0) else { continue }
        let children = attribute(item.0, "AXChildren") as? [AXUIElement] ?? []
        stack.append(contentsOf: children.reversed().map { ($0, item.1 + 1) })
    }
    return result
}

func poll<T>(_ seconds: Double, _ operation: () -> T?) -> T? {
    let deadline = Date().addingTimeInterval(seconds)
    repeat {
        if let value = operation() { return value }
        Thread.sleep(forTimeInterval: 0.15)
    } while Date() < deadline
    return nil
}

func origin(of url: URL) -> String? {
    guard url.scheme == "https", let host = url.host?.lowercased() else { return nil }
    return url.port.map { "https://\(host):\($0)" } ?? "https://\(host)"
}

func isDialog(_ element: AXUIElement) -> Bool {
    role(element) == "AXDialog" || role(element) == "AXSheet"
        || ["AXApplicationDialog", "AXDialog"].contains(string(element, "AXSubrole"))
}

// MARK: Real input events

func post(_ type: CGEventType, _ point: CGPoint) {
    CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
}

/// Moves the real cursor steadily so the recording shows where attention goes.
func glide(to target: CGPoint, seconds: Double = 0.7) {
    let start = CGEvent(source: nil)?.location ?? target
    let steps = 36
    for step in 1...steps {
        let t = Double(step) / Double(steps)
        let eased = t * t * (3 - 2 * t)
        post(.mouseMoved, CGPoint(x: start.x + (target.x - start.x) * eased, y: start.y + (target.y - start.y) * eased))
        Thread.sleep(forTimeInterval: seconds / Double(steps))
    }
}

func click(_ point: CGPoint) {
    glide(to: point, seconds: 0.35)
    post(.leftMouseDown, point)
    Thread.sleep(forTimeInterval: 0.05)
    post(.leftMouseUp, point)
}

func press(_ element: AXUIElement) throws {
    if AXUIElementPerformAction(element, kAXPressAction as CFString) != .success { click(try center(element)) }
}

func key(_ code: CGKeyCode, command: Bool = false, pid: pid_t) {
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
        if command { event?.flags = .maskCommand }
        event?.postToPid(pid)
        Thread.sleep(forTimeInterval: 0.04)
    }
}

// MARK: Clipboard save/restore (also restored on SIGTERM)

let clipboardLock = NSLock()
var savedClipboard: [[(NSPasteboard.PasteboardType, Data)]]?

func saveClipboard() {
    clipboardLock.lock(); defer { clipboardLock.unlock() }
    savedClipboard = (NSPasteboard.general.pasteboardItems ?? []).map { item in
        item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
    }
}

func restoreClipboard() {
    clipboardLock.lock(); defer { clipboardLock.unlock() }
    guard let saved = savedClipboard else { return }
    savedClipboard = nil
    let board = NSPasteboard.general
    board.clearContents()
    board.writeObjects(saved.map { pairs -> NSPasteboardItem in
        let item = NSPasteboardItem()
        for (type, data) in pairs { item.setData(data, forType: type) }
        return item
    })
}

func withClipboard<T>(_ body: () throws -> T) rethrows -> T {
    saveClipboard()
    defer { restoreClipboard() }
    return try body()
}

// MARK: Input specs

struct Spec {
    let origin, requestName, url, method, body, curl: String
    let status: Int
    let markers: [String]

    init(_ line: String?) throws {
        guard let data = line?.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(raw.keys) == ["origin", "request_name", "url", "method", "body", "curl", "expected_status", "expected_markers"],
              let origin = raw["origin"] as? String, let requestName = raw["request_name"] as? String,
              let url = raw["url"] as? String, let method = raw["method"] as? String, let body = raw["body"] as? String,
              let curl = raw["curl"] as? String, let status = raw["expected_status"] as? Int,
              let markers = raw["expected_markers"] as? [String], !markers.isEmpty,
              origin.hasPrefix("https://"), url.hasPrefix("http://127.0.0.1:"),
              curl.hasPrefix("curl -X \(method) '\(url)' ") else {
            throw Failure(reason: "the request spec is invalid")
        }
        self.origin = origin
        self.requestName = requestName
        self.url = url
        self.method = method
        self.body = body
        self.curl = curl
        self.status = status
        self.markers = markers
    }
}

func shareLink(_ value: String, origin: String) -> Bool {
    let pattern = "^" + NSRegularExpression.escapedPattern(for: origin) + "/r/[A-Za-z0-9_-]{4,64}$"
    return value.range(of: pattern, options: .regularExpression) != nil
}

func sameJSON(_ left: String, _ right: String) -> Bool {
    guard let a = try? JSONSerialization.jsonObject(with: Data(left.utf8)),
          let b = try? JSONSerialization.jsonObject(with: Data(right.utf8)) else { return false }
    return (a as AnyObject).isEqual(b)
}

// MARK: Hoppscotch in Chrome

struct Prepared {
    let editor: AXUIElement
    let body: AXUIElement
    let send: AXUIElement
}

struct Response {
    let row: CGRect?
    let status: AXUIElement?
    let markers: [(String, AXUIElement)]
    let snapshot: String
}

final class Hoppscotch {
    let app: NSRunningApplication
    let window: AXUIElement
    let web: AXUIElement

    /// Exactly one Chrome window whose active web area is on the configured origin; other windows are never touched.
    init(origin wanted: String) throws {
        guard AXIsProcessTrusted() else { throw Failure(reason: "Accessibility permission is unavailable") }
        var found: [(NSRunningApplication, AXUIElement, AXUIElement)] = []
        for _ in 0..<12 where found.isEmpty {
            for candidate in NSRunningApplication.runningApplications(withBundleIdentifier: chromeBundle) {
                let element = AXUIElementCreateApplication(candidate.processIdentifier)
                AXUIElementSetMessagingTimeout(element, 1.0)
                AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                for window in attribute(element, "AXWindows") as? [AXUIElement] ?? [] {
                    let areas = walk(window, limit: 4000) { role($0) != "AXWebArea" }.filter { role($0) == "AXWebArea" }
                    if let area = areas.first(where: { ((attribute($0, "AXURL") as? URL).flatMap(origin(of:))) == wanted }) {
                        found.append((candidate, window, area))
                    }
                }
            }
            if found.isEmpty { Thread.sleep(forTimeInterval: 0.3) }
        }
        guard found.count == 1 else {
            throw Failure(reason: "exactly one Google Chrome window must show the configured Hoppscotch origin (found \(found.count))")
        }
        app = found[0].0
        window = found[0].1
        web = found[0].2
    }

    func nodes() -> [AXUIElement] { walk(web) }

    func first(_ match: (AXUIElement) -> Bool) -> AXUIElement? { nodes().first(where: match) }

    func focus() throws {
        app.activate(options: [])
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        let application = AXUIElementCreateApplication(app.processIdentifier)
        guard poll(8, {
            guard app.isActive,
                  let focused = attribute(application, kAXFocusedWindowAttribute) else { return nil as Bool? }
            return CFEqual(focused, self.window) ? true : nil
        }) == true else {
            throw Failure(reason: "the configured Hoppscotch window could not receive focus")
        }
    }

    func urlEditor() -> AXUIElement? {
        first { element in
            ["AXTextArea", "AXTextField"].contains(role(element))
                && (string(element, "AXDescription") == urlEditorDescription || string(element, "AXPlaceholderValue") == urlEditorDescription)
        }
    }

    func editorValue() -> String? { urlEditor().map { string($0, "AXValue") } }

    func sendButton() -> AXUIElement? {
        first { string($0, "AXDOMIdentifier") == "send" || string($0, "AXIdentifier") == "send" }
    }

    /// The open request tab carrying the saved request name, in the tab strip right above the URL row.
    func requestTab(_ name: String, editor: CGRect) -> AXUIElement? {
        nodes().filter { element in
            guard labels(element).contains(name), let rect = frame(element) else { return false }
            return rect.maxY <= editor.minY + 2 && editor.minY - rect.midY <= 140 && rect.minX >= editor.minX - 180
        }.max { (frame($0)?.midY ?? 0) < (frame($1)?.midY ?? 0) }
    }

    /// Presses a request-pane tab such as "Body" or "Authorization" below the URL row.
    func openPanel(_ name: String, editor: CGRect) throws {
        guard let tab = poll(4, {
            first { element in
                guard pressableRoles.contains(role(element)), let rect = frame(element), rect.minY > editor.maxY else { return false }
                return labels(element).contains { $0 == name || $0.hasPrefix(name + " ") }
            }
        }) else { throw Failure(reason: "the \(name) request tab was not found") }
        try press(tab)
        Thread.sleep(forTimeInterval: 0.5)
    }

    func confirmImportDialog() throws {
        guard let dialog = poll(2, { first { isDialog($0) && walk($0, limit: 400).contains { labels($0).contains { $0.contains("cURL") } } } }) else { return }
        guard let confirm = walk(dialog, limit: 400).first(where: { role($0) == "AXButton" && labels($0).contains("Import") }) else {
            throw Failure(reason: "the Import cURL dialog has no Import button")
        }
        try press(confirm)
        Thread.sleep(forTimeInterval: 0.6)
    }

    /// Replaces the unsaved editor values of the saved request through Hoppscotch's paste-cURL import. Never saves.
    func prepare(_ spec: Spec) throws -> Prepared {
        try focus()
        guard let editor = poll(8, { urlEditor() }), let editorFrame = frame(editor) else {
            throw Failure(reason: "the Hoppscotch URL editor was not found")
        }
        guard let tab = requestTab(spec.requestName, editor: editorFrame) else {
            throw Failure(reason: "the saved request tab is not open in Hoppscotch")
        }
        click(try center(tab))
        Thread.sleep(forTimeInterval: 0.6)
        guard let target = poll(4, { urlEditor() }) else { throw Failure(reason: "the URL editor disappeared") }
        try withClipboard {
            let board = NSPasteboard.general
            board.clearContents()
            board.setString(spec.curl, forType: .string)
            click(try center(target))
            AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            key(0, command: true, pid: app.processIdentifier)
            key(9, command: true, pid: app.processIdentifier)
            Thread.sleep(forTimeInterval: 0.8)
        }
        try confirmImportDialog()
        guard poll(8, { editorValue() == spec.url ? true : nil }) != nil,
              let editor = urlEditor(), let rect = frame(editor) else {
            throw Failure(reason: "Hoppscotch did not import the local request URL")
        }
        guard first({ element in
            guard labels(element).contains(spec.method), let method = frame(element) else { return false }
            return abs(method.midY - rect.midY) <= 14 && method.maxX <= rect.minX + 4
        }) != nil else { throw Failure(reason: "Hoppscotch does not show the imported method") }
        try keepName(spec.requestName, editor: rect)
        try openPanel("Authorization", editor: rect)
        guard poll(4, { nodes().contains { element in
            labels(element).contains("This request does not use any authorization")
        } ? true : nil }) != nil else {
            throw Failure(reason: "the request authorization is not provably None")
        }
        try openPanel("Headers", editor: rect)
        let forbiddenHeaders = Set(["authorization", "proxy-authorization", "cookie", "x-api-key", "ap-signature"])
        guard !nodes().contains(where: { element in
            ["AXTextField", "AXTextArea"].contains(role(element))
                && forbiddenHeaders.contains(string(element, "AXValue").lowercased())
        }) else { throw Failure(reason: "the imported request retained a credential header") }
        try openPanel("Body", editor: rect)
        guard let body = poll(5, {
            first { ["AXTextArea", "AXTextField"].contains(role($0)) && sameJSON(string($0, "AXValue"), spec.body) }
        }) else { throw Failure(reason: "Hoppscotch does not show the synthetic request body") }
        guard let send = sendButton() else { throw Failure(reason: "the Send button (id send) was not found") }
        return Prepared(editor: editor, body: body, send: send)
    }

    /// Keeps the request recognizable without saving: restore the tab name only through the editor name field.
    func keepName(_ name: String, editor: CGRect) throws {
        if poll(2, { requestTab(name, editor: editor) }) != nil { return }
        guard let field = first({ element in
            role(element) == "AXTextField"
                && (["Request name", "Untitled"].contains(string(element, "AXPlaceholderValue"))
                    || string(element, "AXDescription") == "Request name")
        }) else { throw Failure(reason: "cURL import renamed the request and no request-name field was found") }
        AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, name as CFString)
        guard poll(3, { requestTab(name, editor: editor) }) != nil else {
            throw Failure(reason: "the request name could not be restored without saving")
        }
    }

    func target() throws -> [String: Int] {
        guard let windowFrame = frame(window), let webFrame = frame(web) else { throw Failure(reason: "the Chrome window has no frame") }
        let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let matches = rows.compactMap { row -> (Int, CGRect)? in
            guard (row[kCGWindowOwnerPID as String] as? Int32) == app.processIdentifier,
                  (row[kCGWindowLayer as String] as? Int) == 0, let number = row[kCGWindowNumber as String] as? Int,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  abs(rect.minX - windowFrame.minX) <= 2, abs(rect.minY - windowFrame.minY) <= 2,
                  abs(rect.width - windowFrame.width) <= 2, abs(rect.height - windowFrame.height) <= 2 else { return nil }
            return (number, rect)
        }
        guard matches.count == 1 else { throw Failure(reason: "the Hoppscotch window could not be matched to one capture window") }
        let (number, rect) = matches[0]
        return ["id": number, "width": Int(rect.width), "height": Int(rect.height),
                "web_top": Int((webFrame.minY - rect.minY).rounded())]
    }

    func response(_ spec: Spec, below editor: CGRect) -> Response {
        let items = nodes().compactMap { element -> (AXUIElement, CGRect, [String])? in
            guard let rect = frame(element), rect.minY > editor.maxY else { return nil }
            let text = labels(element)
            return text.isEmpty ? nil : (element, rect, text)
        }
        let code = String(spec.status)
        func hasCode(_ value: String) -> Bool {
            value.components(separatedBy: CharacterSet.decimalDigits.inverted).contains(code)
        }
        guard let row = items.first(where: { item in item.2.contains { $0.lowercased().hasPrefix("status") } }) else {
            return Response(row: nil, status: nil, markers: [], snapshot: "")
        }
        let region = items.filter { $0.1.minY >= row.1.minY - 2 && $0.1.minX >= row.1.minX - 20 }
        let snapshot = region.map { $0.2.joined(separator: " ") }.joined(separator: "\n")
        let status = row.2.contains(where: hasCode) ? row.0 : region.first { item in
            abs(item.1.midY - row.1.midY) <= 10 && item.1.minX >= row.1.minX && item.2.contains { $0.hasPrefix(code) && hasCode($0) }
        }?.0
        let markers = spec.markers.compactMap { marker in
            region.first { $0.1.minY >= row.1.midY && $0.2.contains { $0.contains(marker) } }.map { (marker, $0.0) }
        }
        return Response(row: row.1, status: status, markers: markers, snapshot: snapshot)
    }

    /// Called only after the recorder is running: real cursor over URL and payload, real click on Send, then response.
    func run(_ prepared: Prepared, _ spec: Spec) throws -> [String: Any] {
        guard editorValue() == spec.url, let editor = frame(prepared.editor) else {
            throw Failure(reason: "the request URL changed before Send")
        }
        let before = response(spec, below: editor)
        glide(to: try center(prepared.editor))
        Thread.sleep(forTimeInterval: 1.0)
        glide(to: try center(prepared.body))
        Thread.sleep(forTimeInterval: 1.0)
        click(try center(prepared.send))
        var cleared = false
        var last = before
        let deadline = Date().addingTimeInterval(36)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.2)
            last = response(spec, below: editor)
            if last.row == nil { cleared = true; continue }
            if last.status != nil && last.markers.count == spec.markers.count { break }
        }
        let fresh = before.row == nil || cleared || last.snapshot != before.snapshot
        guard let status = last.status, last.markers.count == spec.markers.count else {
            throw Failure(reason: "Hoppscotch did not show the expected status and markers after Send")
        }
        guard fresh else { throw Failure(reason: "the visible response could not be proven newer than the click") }
        glide(to: try center(status))
        Thread.sleep(forTimeInterval: 1.2)
        glide(to: try center(last.markers[0].1))
        Thread.sleep(forTimeInterval: 0.8)
        return ["status": spec.status, "markers": last.markers.map { $0.0 }, "url": editorValue() ?? "", "fresh": fresh]
    }

    /// Creates a share link for the sanitized, unsaved request through Hoppscotch's own Share dialog.
    func share(_ spec: Spec) throws -> String {
        let prepared = try prepare(spec)
        guard let editor = frame(prepared.editor) else { throw Failure(reason: "the URL editor has no frame") }
        // Hoppscotch's documented request.share-request shortcut opens the native
        // share modal without saving or creating a collection request.
        _ = editor
        key(32, command: true, pid: app.processIdentifier)
        guard let dialog = poll(6, { first(isDialog) }) else { throw Failure(reason: "the Share dialog did not open") }
        let buttons = { (names: [String]) in
            walk(dialog, limit: 2000).first { role($0) == "AXButton" && labels($0).contains { names.contains($0) } }
        }
        if let linkOption = walk(dialog, limit: 2000).first(where: {
            pressableRoles.contains(role($0)) && labels($0).contains("Link")
        }) { try press(linkOption) }
        if let create = buttons(["Create", "Create link", "Create Link"]) {
            try press(create)
        }
        guard let copy = poll(10, { buttons(["Copy link", "Copy Link"]) }) else {
            throw Failure(reason: "the Share dialog offers no Copy link action")
        }
        let link: String? = try withClipboard {
            let board = NSPasteboard.general
            board.clearContents()
            let count = board.changeCount
            try press(copy)
            return poll(5) { board.changeCount != count ? board.string(forType: .string) : nil }
        }
        guard let link = link?.trimmingCharacters(in: .whitespacesAndNewlines), shareLink(link, origin: spec.origin) else {
            key(53, pid: app.processIdentifier)
            throw Failure(reason: "Hoppscotch did not copy a share link on the configured origin")
        }
        let visible = walk(dialog, limit: 2000).contains { labels($0).contains { $0.contains(link) } }
        key(53, pid: app.processIdentifier)
        guard visible else { throw Failure(reason: "the copied link is not shown in the Share dialog") }
        return link
    }

    /// Confirms each configured link from the UI without sending any request.
    func verify(_ links: [String], origin: String) throws -> [String] {
        guard links.allSatisfy({ shareLink($0, origin: origin) }) else { throw Failure(reason: "a link is not on the configured origin") }
        func visible() -> Bool {
            let texts = nodes().flatMap { labels($0) + [(attribute($0, "AXURL") as? URL)?.absoluteString ?? ""] }
            return links.allSatisfy { link in texts.contains { $0.contains(link) } }
        }
        try focus()
        if visible() { return links }
        if let panel = first({ pressableRoles.contains(role($0)) && labels($0).contains("Shared Requests") }) {
            try press(panel)
            if poll(5, { visible() ? true : nil }) != nil { return links }
        }
        throw Failure(reason: "Hoppscotch does not show every configured request link")
    }
}

// MARK: OCR

func recognize(_ path: String) throws -> [[String: Any]] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false
    try VNImageRequestHandler(url: URL(fileURLWithPath: path)).perform([request])
    return (request.results ?? []).compactMap { observation in
        guard let candidate = observation.topCandidates(1).first else { return nil }
        let box = observation.boundingBox
        return ["text": candidate.string, "x": box.minX, "y": 1 - box.maxY, "width": box.width, "height": box.height]
    }
}

// MARK: Entry point

func emit(_ value: Any) throws {
    let data = try JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])
    print(String(decoding: data, as: UTF8.self))
    fflush(stdout)
}

signal(SIGTERM, SIG_IGN)
let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
termination.setEventHandler {
    restoreClipboard()
    exit(143)
}
termination.resume()

let arguments = Array(CommandLine.arguments.dropFirst())
NSApplication.shared.setActivationPolicy(.accessory)
do {
    switch (arguments.first, arguments.count) {
    case ("ocr", 2):
        try emit(try recognize(arguments[1]))
    case ("shot", 1):
        let spec = try Spec(readLine())
        let client = try Hoppscotch(origin: spec.origin)
        let prepared = try client.prepare(spec)
        try emit(try client.target())
        guard readLine() == "recording" else { throw Failure(reason: "the recorder handshake was not received") }
        try emit(try client.run(prepared, spec))
    case ("share", 1):
        let spec = try Spec(readLine())
        try emit(["link": try Hoppscotch(origin: spec.origin).share(spec)])
    case ("links", 1):
        guard let data = readLine()?.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any], Set(raw.keys) == ["origin", "links"],
              let origin = raw["origin"] as? String, let links = raw["links"] as? [String], !links.isEmpty else {
            throw Failure(reason: "the links request is invalid")
        }
        try emit(["verified": try Hoppscotch(origin: origin).verify(links, origin: origin)])
    default:
        throw Failure(reason: "usage: Hoppscotch shot|share|links|ocr <image>")
    }
} catch let failure as Failure {
    restoreClipboard()
    fputs("Hoppscotch demo: \(failure.reason)\n", stderr)
    exit(1)
} catch {
    restoreClipboard()
    fputs("Hoppscotch demo: \(error)\n", stderr)
    exit(1)
}
