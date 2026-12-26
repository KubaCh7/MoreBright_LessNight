// Hold-fn window moving. Run on a Mac (CI):
//   swiftc -o movertests MoreBrightLessNight/System/WindowMover.swift Tests/WindowMoverTests/main.swift && ./movertests
// With Accessibility access it presses fn, moves the cursor and checks a real window of another process.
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
    app.run()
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
func moveCursor(to p: CGPoint) {
    let event = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)!
    event.flags = fnDown ? .maskSecondaryFn : []
    event.post(tap: .cghidEventTap)
}
func glide(from a: CGPoint, by d: CGVector) {
    for i in 1...20 {
        let t = CGFloat(i) / 20
        moveCursor(to: CGPoint(x: a.x + d.dx * t, y: a.y + d.dy * t))
        pump(0.02)
    }
    pump(0.4)
}

let mover = WindowMover()
mover.start(prompt: false)
pump(3)
if let start = helperFrame() {
    let grab = CGPoint(x: start.midX, y: start.midY)
    moveCursor(to: grab); pump(0.3)

    glide(from: grab, by: CGVector(dx: 60, dy: 40))
    check(helperFrame() == start, "e2e: without fn the window stays")

    moveCursor(to: grab); pump(0.3)
    fn(true); pump(0.2)
    glide(from: grab, by: CGVector(dx: 120, dy: 80))
    let moved = helperFrame() ?? .zero
    print("      start \(start) moved \(moved)")
    check(abs(moved.minX - start.minX - 120) <= 2 && abs(moved.minY - start.minY - 80) <= 2, "e2e: with fn the window follows the cursor")
    check(moved.size == start.size, "e2e: size unchanged")
    check(NSWorkspace.shared.frontmostApplication?.processIdentifier == helper.processIdentifier, "e2e: moved window comes to the front")

    fn(false); pump(0.3)
    glide(from: CGPoint(x: grab.x + 120, y: grab.y + 80), by: CGVector(dx: -80, dy: -50))
    check(helperFrame() == moved, "e2e: after releasing fn the window stays")

    mover.stop()
    moveCursor(to: CGPoint(x: moved.midX, y: moved.midY)); pump(0.2)
    fn(true); pump(0.2)
    glide(from: CGPoint(x: moved.midX, y: moved.midY), by: CGVector(dx: 50, dy: 50))
    fn(false)
    check(helperFrame() == moved, "e2e: switched off means off")
} else {
    check(false, "e2e: helper window didn't appear")
}
helper.terminate()
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
