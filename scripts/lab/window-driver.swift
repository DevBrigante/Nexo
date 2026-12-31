// Drives the real window of an app through macOS Accessibility, for scripts/lab/rehearse-update.sh on a disposable CI runner.
// One command per run. Ends with 0 when done, 1 when what it waited for never came, 2 for bad usage, and 3 without permission.
import ApplicationServices
import Foundation

func stop(_ code: Int32, _ why: String) -> Never {
    FileHandle.standardError.write(Data("window-driver: \(why)\n".utf8))
    exit(code)
}

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func text(_ element: AXUIElement, _ name: String) -> String {
    (attribute(element, name) as? String) ?? ""
}

func elements(_ element: AXUIElement, _ name: String) -> [AXUIElement] {
    (attribute(element, name) as? [AXUIElement]) ?? []
}

func frame(_ element: AXUIElement) -> CGRect? {
    guard let position = attribute(element, "AXPosition"), CFGetTypeID(position) == AXValueGetTypeID(),
          let size = attribute(element, "AXSize"), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
    var rect = CGRect.zero
    guard AXValueGetValue(position as! AXValue, .cgPoint, &rect.origin),
          AXValueGetValue(size as! AXValue, .cgSize, &rect.size) else { return nil }
    return rect
}

/// Every element of the windows, or of the menu bar, from the top down.
func all(under roots: [AXUIElement]) -> [(element: AXUIElement, depth: Int)] {
    var found: [(AXUIElement, Int)] = []
    func visit(_ element: AXUIElement, _ depth: Int) {
        guard depth < 40, found.count < 5000 else { return }
        found.append((element, depth))
        for child in elements(element, "AXChildren") { visit(child, depth + 1) }
    }
    for root in roots { visit(root, 0) }
    return found
}

/// What VoiceOver would say of it.
func words(_ element: AXUIElement) -> [String] {
    ["AXTitle", "AXDescription", "AXValue"].map { text(element, $0) }.filter { !$0.isEmpty }
}

func wait(_ seconds: Double, for done: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while true {
        if done() { return true }
        if Date() >= end { return false }
        usleep(100_000)
    }
}

let arguments = CommandLine.arguments
guard arguments.count >= 2 else { stop(2, "usage: window-driver <command> ...") }
let command = arguments[1]

func argument(_ index: Int) -> String {
    guard arguments.count > index else { stop(2, "missing argument \(index - 1) of \(command)") }
    return arguments[index]
}

func number(_ index: Int) -> Double {
    guard let value = Double(argument(index)) else { stop(2, "not a number: argument \(index - 1) of \(command)") }
    return value
}

func application(_ index: Int) -> AXUIElement {
    guard let pid = pid_t(argument(index)), pid > 1 else { stop(2, "not a process") }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 2)
    return app
}

func post(_ event: CGEvent?) {
    guard let event else { stop(1, "could not make an event") }
    event.post(tap: .cghidEventTap)
    usleep(15_000)
}

let source = CGEventSource(stateID: .hidSystemState)

func key(_ code: CGKeyCode, _ flags: CGEventFlags = []) {
    for isDown in [true, false] {
        let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: isDown)
        event?.flags = flags
        post(event)
    }
}

func mouse(_ type: CGEventType, _ point: CGPoint) {
    post(CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left))
}

if command == "trusted" {
    let bounds = CGDisplayBounds(CGMainDisplayID())
    print("accessibility=\(AXIsProcessTrusted()) events=\(CGPreflightPostEventAccess())",
          "screen=\(Int(bounds.width))x\(Int(bounds.height))")
    exit(AXIsProcessTrusted() ? 0 : 3)
}
guard AXIsProcessTrusted() else { stop(3, "this process has no Accessibility permission") }

switch command {
case "dump": // <pid>
    for (element, depth) in all(under: elements(application(2), "AXWindows")) {
        let said = words(element).map { String($0.replacingOccurrences(of: "\n", with: " | ").prefix(300)) }
        print(String(repeating: " ", count: depth) + text(element, "AXRole"), said)
    }

case "terminal": // <pid>: the lines in view, of every terminal
    for (element, _) in all(under: elements(application(2), "AXWindows")) where text(element, "AXRole") == "AXTextArea" {
        print(text(element, "AXValue"))
    }

case "wheel": // <pid> <lines>, over the middle of the main window: positive goes back in the history
    guard let window = elements(application(2), "AXWindows").first, let place = frame(window) else { stop(1, "no window") }
    mouse(.mouseMoved, CGPoint(x: place.midX, y: place.midY))
    post(CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 1, wheel1: Int32(number(3)), wheel2: 0, wheel3: 0))

case "text": // <pid> <seconds> <part>: prints the first text that has this part
    let app = application(2), part = argument(4)
    var found = ""
    guard wait(number(3), for: {
        for (element, _) in all(under: elements(app, "AXWindows")) {
            if let match = words(element).first(where: { $0.contains(part) }) {
                found = match
                return true
            }
        }
        return false
    }) else { stop(1, "no text with: \(part)") }
    print(found)

case "press": // <pid> <seconds> <label>: a button of the window
    let app = application(2), label = argument(4)
    let roles: Set<String> = ["AXButton", "AXMenuItem"]
    guard wait(number(3), for: {
        for (element, _) in all(under: elements(app, "AXWindows")) {
            guard roles.contains(text(element, "AXRole")), attribute(element, "AXEnabled") as? Bool != false,
                  words(element).contains(label) else { continue }
            let result = AXUIElementPerformAction(element, "AXPress" as CFString)
            // The answer may be lost when the press itself keeps the app busy.
            if result == .success || result == .cannotComplete { return true }
        }
        return false
    }) else { stop(1, "no button to press: \(label)") }

case "menu", "has-menu": // <pid> <seconds> <title>: an item of the menu bar
    let app = application(2), title = argument(4)
    guard wait(number(3), for: {
        guard let bar = attribute(app, "AXMenuBar"), CFGetTypeID(bar) == AXUIElementGetTypeID() else { return false }
        for (element, _) in all(under: [bar as! AXUIElement]) {
            guard text(element, "AXRole") == "AXMenuItem", text(element, "AXTitle") == title else { continue }
            if command == "has-menu" { return true }
            let result = AXUIElementPerformAction(element, "AXPress" as CFString)
            if result == .success || result == .cannotComplete { return true }
        }
        return false
    }) else { stop(1, "no menu item: \(title)") }

case "front": // <pid>
    let app = application(2)
    AXUIElementSetAttributeValue(app, "AXFrontmost" as CFString, kCFBooleanTrue)
    guard wait(5, for: { attribute(app, "AXFrontmost") as? Bool == true }) else { stop(1, "the app did not come to the front") }

case "drag", "click": // <pid> <x> <y> [<x> <y>], as fractions of the main window
    let app = application(2)
    AXUIElementSetAttributeValue(app, "AXFrontmost" as CFString, kCFBooleanTrue)
    guard let window = elements(app, "AXWindows").first, let place = frame(window) else { stop(1, "no window") }
    func point(_ index: Int) -> CGPoint {
        CGPoint(x: place.minX + place.width * number(index), y: place.minY + place.height * number(index + 1))
    }
    let start = point(3), end = command == "drag" ? point(5) : start
    mouse(.mouseMoved, start)
    usleep(200_000)
    mouse(.leftMouseDown, start)
    if command == "drag" {
        for step in 1...30 {
            let part = CGFloat(step) / 30
            mouse(.leftMouseDragged, CGPoint(x: start.x + (end.x - start.x) * part, y: start.y + (end.y - start.y) * part))
        }
    }
    usleep(100_000)
    mouse(.leftMouseUp, end)
    print("window \(Int(place.width))x\(Int(place.height)) at \(Int(place.minX)),\(Int(place.minY))")

case "type": // <text>, to whatever has the keyboard
    for character in argument(2) {
        let units = Array(String(character).utf16)
        for isDown in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: isDown)
            event?.flags = []
            event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            post(event)
        }
    }

case "key": // return or go-to-folder
    switch argument(2) {
    case "return": key(36)
    case "go-to-folder": key(5, [.maskCommand, .maskShift])
    default: stop(2, "unknown key")
    }

default: stop(2, "unknown command: \(command)")
}
