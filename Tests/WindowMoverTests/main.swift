// fn + left drag window moving. Run on a Mac (CI):
//   swiftc -o movertests MoreBrightLessNight/System/WindowMover.swift Tests/WindowMoverTests/main.swift && ./movertests
// With Accessibility access it presses fn, drags and checks a real window of another process.
import AppKit
import Carbon.HIToolbox

setvbuf(stdout, nil, _IONBF, 0)
let app = NSApplication.shared

if CommandLine.arguments.contains("--window") {
    // Helper process: just a plain window to move.
    app.setActivationPolicy(.regular)
    let window = NSWindow(contentRect: NSRect(x: 300, y: 300, width: 320, height: 240),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.title = "Mover target"
    window.orderFrontRegardless()
    // Report every press this app receives, so the test can tell swallowed from forwarded.
    let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { event in
        print(event.type == .leftMouseDown ? "D" : "U", terminator: "")
        return event
    }
    app.run()
    _ = monitor
    exit(0)
}

var failures = 0
func check(_ ok: Bool, _ message: String) {
    print((ok ? "PASS  " : "FAIL  ") + message)
    if !ok { failures += 1 }
}
func pump(_ seconds: Double) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if let event = app.nextEvent(matching: .any, until: Date().addingTimeInterval(0.02), inMode: .default, dequeue: true) {
            app.sendEvent(event)
        }
    }
}

// 1. Which window gets picked.
func entry(_ number: Int, layer: Int, alpha: Double = 1, _ rect: CGRect) -> [String: Any] {
    [kCGWindowNumber as String: number, kCGWindowLayer as String: layer, kCGWindowAlpha as String: alpha,
     kCGWindowOwnerPID as String: 1000 + number, kCGWindowBounds as String: rect.dictionaryRepresentation]
}
let big = CGRect(x: 0, y: 0, width: 1000, height: 800)
let small = CGRect(x: 100, y: 100, width: 200, height: 200)
let list = [entry(1, layer: 2_147_483_628, big), entry(2, layer: 24, big), entry(3, layer: 0, alpha: 0, big),
            entry(4, layer: 0, small), entry(5, layer: 0, big)]
check(WindowMover.topWindow(at: CGPoint(x: 150, y: 150), in: list)?.number == 4, "pick: front window, EDR overlay / menu bar / invisible skipped")
check(WindowMover.topWindow(at: CGPoint(x: 500, y: 500), in: list)?.number == 5, "pick: window behind when the front one isn't there")
check(WindowMover.topWindow(at: CGPoint(x: 5000, y: 0), in: list) == nil, "pick: nothing on the desktop")

// 2. End to end.
guard AXIsProcessTrusted() else {
    print("SKIP  end to end: no Accessibility access")
    exit(failures == 0 ? 0 : 1)
}
let helper = Process()
helper.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
helper.arguments = ["--window"]
let output = Pipe()
helper.standardOutput = output
var received = ""
output.fileHandleForReading.readabilityHandler = { handle in
    let text = String(decoding: handle.availableData, as: UTF8.self)
    DispatchQueue.main.async { received += text }
}
try! helper.run()

func helperFrame() -> CGRect? {
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    for w in windows where (w[kCGWindowOwnerPID as String] as? Int32) == helper.processIdentifier && (w[kCGWindowLayer as String] as? Int) == 0 {
        if let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b as CFDictionary) { return r }
    }
    return nil
}
let source = CGEventSource(stateID: .hidSystemState)
var fnDown = false
func fn(_ down: Bool) {
    fnDown = down
    let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Function), keyDown: down)!
    event.type = .flagsChanged
    event.flags = down ? .maskSecondaryFn : []
    event.post(tap: .cghidEventTap)
}
func mouse(_ type: CGEventType, _ p: CGPoint) {
    let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: .left)!
    event.flags = fnDown ? .maskSecondaryFn : []
    event.setIntegerValueField(.mouseEventClickState, value: 1)
    event.post(tap: .cghidEventTap)
}
func glide(_ type: CGEventType, from a: CGPoint, by d: CGVector) {
    for i in 1...20 {
        let t = CGFloat(i) / 20
        mouse(type, CGPoint(x: a.x + d.dx * t, y: a.y + d.dy * t))
        pump(0.02)
    }
    pump(0.3)
}
func dragLeft(from a: CGPoint, by d: CGVector) {
    mouse(.mouseMoved, a); pump(0.2)
    mouse(.leftMouseDown, a); pump(0.05)
    glide(.leftMouseDragged, from: a, by: d)
    mouse(.leftMouseUp, CGPoint(x: a.x + d.dx, y: a.y + d.dy)); pump(0.4)
}

/// Runs `work` off the main thread while watching the window's position every 2 ms.
struct Motion {
    var positions = 0, seconds = 0.0, longestStop = 0.0
    var perSecond: Double { Double(positions) / max(seconds, 0.001) }
    var text: String { String(format: "%d positions in %.2f s = %.0f per second, longest stop %.0f ms", positions, seconds, perSecond, longestStop * 1000) }
}
func sample(_ work: @escaping () -> Void) -> Motion {
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    let id = windows.first { ($0[kCGWindowOwnerPID as String] as? Int32) == helper.processIdentifier && ($0[kCGWindowLayer as String] as? Int) == 0 }?[kCGWindowNumber as String] as? Int ?? 0
    var motion = Motion()
    var workDone = false, samplerDone = false // main thread
    let running = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        let began = Date()
        var result = Motion(), last: CGFloat?, lastChange = began
        while running.wait(timeout: .now()) == .timedOut {
            var ids: [UnsafeRawPointer?] = [UnsafeRawPointer(bitPattern: id)]
            let array = CFArrayCreate(nil, &ids, 1, nil)
            if let info = (CGWindowListCreateDescriptionFromArray(array) as? [[String: Any]])?.first,
               let b = info[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b as CFDictionary),
               r.minX != last {
                let now = Date()
                if last != nil {
                    result.positions += 1
                    // The first change also contains the start-up time.
                    if result.positions > 1 { result.longestStop = max(result.longestStop, now.timeIntervalSince(lastChange)) }
                }
                last = r.minX
                lastChange = now
            }
            usleep(2000)
        }
        result.seconds = Date().timeIntervalSince(began)
        DispatchQueue.main.async { motion = result; samplerDone = true }
    }
    Thread.detachNewThread {
        work()
        running.signal()
        DispatchQueue.main.async { workDone = true }
    }
    while !(workDone && samplerDone) { pump(0.02) }
    return motion
}

let mover = WindowMover()
mover.start(prompt: false)
pump(3)
if let start = helperFrame() {
    let grab = CGPoint(x: start.midX, y: start.midY)
    received = ""
    dragLeft(from: grab, by: CGVector(dx: 60, dy: 40))
    check(helperFrame() == start, "e2e: left drag without fn leaves the window alone")
    check(received == "DU", "e2e: and reaches the app as usual (\(received))")

    fn(true); pump(0.3)
    mouse(.mouseMoved, grab); pump(0.2)
    glide(.mouseMoved, from: grab, by: CGVector(dx: 60, dy: 40))
    check(helperFrame() == start, "e2e: fn alone leaves the window alone")

    received = ""
    dragLeft(from: grab, by: CGVector(dx: 120, dy: 80))
    let moved = helperFrame() ?? .zero
    print("      start \(start) moved \(moved)")
    check(abs(moved.minX - start.minX - 120) <= 2 && abs(moved.minY - start.minY - 80) <= 2, "e2e: fn + left drag moves the window with the cursor")
    check(moved.size == start.size, "e2e: size unchanged")
    check(received.isEmpty, "e2e: the drag doesn't reach the app (\(received))")
    check(NSWorkspace.shared.frontmostApplication?.processIdentifier == helper.processIdentifier, "e2e: moved window comes to the front")

    let center = CGPoint(x: moved.midX, y: moved.midY)
    received = ""
    mouse(.mouseMoved, center); pump(0.2)
    mouse(.leftMouseDown, center); pump(0.1)
    mouse(.leftMouseUp, center); pump(0.5)
    check(received == "DU", "e2e: fn + click without moving is passed on (\(received))")

    // Smoothness: the window has to follow during the drag, not jump on release.
    let helperApp = AXUIElementCreateApplication(helper.processIdentifier)
    let enhancedUI = "AXEnhancedUserInterface" as CFString
    func enhanced() -> Bool {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(helperApp, enhancedUI, &value)
        return value as? Bool == true
    }

    /// What this machine can do at best: plain position changes at 120 Hz, no mouse involved.
    func rawMoves(enhanced on: Bool) -> Motion {
        AXUIElementSetAttributeValue(helperApp, enhancedUI, on ? kCFBooleanTrue : kCFBooleanFalse); pump(0.3)
        var list: CFTypeRef?
        AXUIElementCopyAttributeValue(helperApp, kAXWindowsAttribute as CFString, &list)
        guard let element = (list as? [AXUIElement])?.first else { return Motion() }
        func put(_ x: CGFloat) {
            var p = CGPoint(x: x, y: moved.minY)
            AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &p)!)
        }
        let result = sample {
            let began = Date()
            for i in 1...240 {
                put(moved.minX + CGFloat(i))
                let wait = began.addingTimeInterval(Double(i) / 120).timeIntervalSinceNow
                if wait > 0 { usleep(UInt32(wait * 1_000_000)) }
            }
        }
        put(moved.minX); pump(0.6)
        return result
    }
    let ceiling = rawMoves(enhanced: false)
    print("      smooth ceiling of this machine: \(ceiling.text)")
    print("      smooth ceiling with enhanced UI left on: \(rawMoves(enhanced: true).text)")

    for isEnhanced in [false, true] {
        let name = isEnhanced ? "enhanced UI app" : "normal app"
        AXUIElementSetAttributeValue(helperApp, enhancedUI, isEnhanced ? kCFBooleanTrue : kCFBooleanFalse); pump(0.3)
        mouse(.mouseMoved, center); pump(0.2)
        mouse(.leftMouseDown, center); pump(0.2)
        let result = sample {
            let began = Date()
            for i in 1...240 { // 2 s at 120 events per second
                mouse(.leftMouseDragged, CGPoint(x: center.x + CGFloat(i), y: center.y))
                let wait = began.addingTimeInterval(Double(i) / 120).timeIntervalSinceNow
                if wait > 0 { usleep(UInt32(wait * 1_000_000)) }
            }
        }
        pump(0.2)
        print("      smooth \(name): \(result.text)")
        check(result.perSecond >= ceiling.perSecond * 0.85, "e2e: \(name) moves as smoothly as the machine allows")
        check(result.longestStop < 0.1, "e2e: \(name) has no visible stops")
        check(abs((helperFrame()?.minX ?? 0) - moved.minX - 240) <= 1, "e2e: \(name) is in place before the button is released")
        glide(.leftMouseDragged, from: CGPoint(x: center.x + 240, y: center.y), by: CGVector(dx: -240, dy: 0))
        mouse(.leftMouseUp, center); pump(0.4)
        check(helperFrame() == moved, "e2e: \(name) is back")
        check(enhanced() == isEnhanced, "e2e: \(name) keeps its enhanced UI setting")
    }
    AXUIElementSetAttributeValue(helperApp, enhancedUI, kCFBooleanFalse); pump(0.2)

    // fn released first: the window keeps following until the button is up.
    mouse(.leftMouseDown, center); pump(0.05)
    glide(.leftMouseDragged, from: center, by: CGVector(dx: -30, dy: -20))
    fn(false); pump(0.1)
    glide(.leftMouseDragged, from: CGPoint(x: center.x - 30, y: center.y - 20), by: CGVector(dx: -30, dy: -20))
    mouse(.leftMouseUp, CGPoint(x: center.x - 60, y: center.y - 40)); pump(0.4)
    let last = helperFrame() ?? .zero
    check(abs(last.minX - moved.minX + 60) <= 2 && abs(last.minY - moved.minY + 40) <= 2, "e2e: releasing fn mid-drag doesn't drop the window")

    received = ""
    dragLeft(from: CGPoint(x: last.midX, y: last.midY), by: CGVector(dx: 40, dy: 40))
    check(helperFrame() == last && received == "DU", "e2e: after releasing fn the mouse is back to normal (\(received))")

    mover.stop(); pump(0.2)
    fn(true); pump(0.2)
    dragLeft(from: CGPoint(x: last.midX, y: last.midY), by: CGVector(dx: 50, dy: 50))
    fn(false)
    check(helperFrame() == last, "e2e: switched off means off")
} else {
    check(false, "e2e: helper window didn't appear")
}
helper.terminate()
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
