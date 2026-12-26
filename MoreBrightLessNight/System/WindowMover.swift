import AppKit
import ApplicationServices
import Carbon.HIToolbox
import os

private let moverLog = Logger(subsystem: "app.morebrightlessnight", category: "windowmover")

/// Hold fn and drag with the left button anywhere in a window: the window follows.
///
/// Modifier changes are observed passively (NSEvent monitors, no typed keys are seen). While
/// fn is down, an event tap for the left mouse button alone keeps the drag away from the app
/// underneath, which would otherwise select text or drag files. A plain fn+click is passed
/// on. Windows are moved through the Accessibility API on a background queue, so a slow app
/// can't block our UI.
final class WindowMover: ObservableObject {
    /// Cursor travel before a press counts as a drag instead of a click.
    static let threshold: CGFloat = 4

    /// Main thread.
    @Published private(set) var isTrusted = AXIsProcessTrusted()
    private(set) var isRunning = false

    private var monitors: [Any] = []
    private var trustTimer: Timer?
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var fnHeld = false
    /// The swallowed press, replayed when it turns out to be a click.
    private var press: CGEvent?
    private var didDrag = false

    private let queue = DispatchQueue(label: "MoreBrightLessNight.windowmover", qos: .userInteractive)

    // queue-confined
    private enum Target {
        case accessibility(app: AXUIElement, window: AXUIElement)
        case own(windowNumber: Int)
    }
    private struct Drag {
        let target: Target
        let origin: CGPoint
        /// The app whose AXEnhancedUserInterface we switched off for the drag.
        var enhancedApp: AXUIElement?
        var isMoving = false
    }
    private var startCursor = CGPoint.zero
    private var lastCursor = CGPoint.zero
    private var drag: Drag?

    /// Newest cursor position the queue hasn't used yet. Moves are sent as fast as the app
    /// takes them and older positions are skipped, so the window never trails behind.
    private let lock = NSLock()
    private var latestCursor: CGPoint?

    deinit {
        monitors.forEach(NSEvent.removeMonitor)
        trustTimer?.invalidate()
        removeTap()
    }

    // MARK: Main thread

    /// `prompt`: show the macOS Accessibility dialog if access is missing.
    func start(prompt: Bool) {
        isRunning = true
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        updateTrust(AXIsProcessTrustedWithOptions([key: prompt] as CFDictionary))
        // Access can be granted (or taken away) at any time and there is no notification.
        trustTimer?.invalidate()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            self?.updateTrust(AXIsProcessTrusted())
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        trustTimer = timer
    }

    func stop() {
        isRunning = false
        trustTimer?.invalidate()
        trustTimer = nil
        removeMonitors()
    }

    static func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
        NSWorkspace.shared.open(url)
    }

    private func updateTrust(_ trusted: Bool) {
        if trusted != isTrusted { isTrusted = trusted }
        if trusted, monitors.isEmpty {
            guard installTap() else { return } // retried by the timer
            // Global: other apps in front. Local: our own Settings window in front.
            if let global = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] event in
                self?.flagsChanged(event)
            }) { monitors.append(global) }
            if let local = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] event in
                self?.flagsChanged(event)
                return event
            }) { monitors.append(local) }
        } else if !trusted {
            removeMonitors()
        }
    }

    private func removeMonitors() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        fnHeld = false
        press = nil
        removeTap()
        queue.async { [weak self] in self?.end() }
    }

    private func flagsChanged(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection([.function, .shift, .control, .option, .command])
        // fn alone. Arrow and F keys also carry .function, hence the key code check.
        fnHeld = event.keyCode == UInt16(kVK_Function) && flags == .function
        updateTap()
    }

    // MARK: Event tap (main thread)

    private func installTap() -> Bool {
        let types: [CGEventType] = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << CGEventMask($1.rawValue)) }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let me = Unmanaged<WindowMover>.fromOpaque(userInfo).takeUnretainedValue()
                return me.handle(type, event) ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            moverLog.error("could not create the mouse event tap")
            return false
        }
        CGEvent.tapEnable(tap: tap, enable: false)
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        self.tap = tap
        tapSource = source
        return true
    }

    private func removeTap() {
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        tapSource = nil
    }

    /// On only while fn is down, or until the button of a running drag is released.
    private func updateTap() {
        guard let tap else { return }
        let wanted = fnHeld || press != nil
        if CGEvent.tapIsEnabled(tap: tap) != wanted { CGEvent.tapEnable(tap: tap, enable: wanted) }
    }

    /// Returns true to keep the event from the app underneath.
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        switch type {
        case .leftMouseDown:
            let modifiers: CGEventFlags = [.maskSecondaryFn, .maskShift, .maskControl, .maskAlternate, .maskCommand]
            guard event.flags.intersection(modifiers) == .maskSecondaryFn,
                  let window = Self.topWindow(at: event.location) else { return false }
            press = event.copy()
            didDrag = false
            let cursor = event.location
            queue.async { [weak self] in self?.begin(window, at: cursor) }
            return true
        case .leftMouseDragged:
            guard let press else { return false }
            let start = press.location, now = event.location
            if hypot(now.x - start.x, now.y - start.y) >= Self.threshold { didDrag = true }
            // Position from the event itself: while the drag is kept from the session, macOS
            // doesn't reliably update the cursor position it reports elsewhere.
            enqueue(now)
            return true
        case .leftMouseUp:
            guard let press else { return false }
            self.press = nil
            let cursor = event.location
            queue.async { [weak self] in
                self?.follow(cursor)
                self?.end()
            }
            if !didDrag, let release = event.copy() {
                // A click, not a drag: hand it to the app. Posted after our tap in the chain.
                press.post(tap: .cgAnnotatedSessionEventTap)
                release.post(tap: .cgAnnotatedSessionEventTap)
            }
            // Not from inside the tap's own callback.
            DispatchQueue.main.async { [weak self] in self?.updateTap() }
            return true
        default: // tapDisabledByTimeout / tapDisabledByUserInput: the release may be lost
            press = nil
            queue.async { [weak self] in self?.end() }
            DispatchQueue.main.async { [weak self] in self?.updateTap() }
            return false
        }
    }

    // MARK: Queue

    /// Any thread.
    private func enqueue(_ cursor: CGPoint) {
        lock.lock()
        let isScheduled = latestCursor != nil
        latestCursor = cursor
        lock.unlock()
        guard !isScheduled else { return }
        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let cursor = self.latestCursor
            self.latestCursor = nil
            self.lock.unlock()
            if let cursor { self.follow(cursor) }
        }
    }

    /// Looks the window up on press, so the first movement isn't delayed.
    private func begin(_ window: WindowInfo, at cursor: CGPoint) {
        end()
        startCursor = cursor
        lastCursor = cursor
        drag = grab(window)
    }

    private func end() {
        if let app = drag?.enhancedApp {
            AXUIElementSetAttributeValue(app, Self.enhancedUI as CFString, kCFBooleanTrue)
        }
        drag = nil
    }

    private func follow(_ cursor: CGPoint) {
        guard let current = drag, cursor != lastCursor else { return }
        lastCursor = cursor
        if !current.isMoving {
            guard hypot(cursor.x - startCursor.x, cursor.y - startCursor.y) >= Self.threshold else { return }
            drag?.isMoving = true
            bringToFront(current.target)
        }
        let position = CGPoint(x: current.origin.x + cursor.x - startCursor.x,
                               y: current.origin.y + cursor.y - startCursor.y)
        if !move(current.target, to: position) { end() }
    }

    private func grab(_ window: WindowInfo) -> Drag? {
        // Accessibility calls to ourselves would run AppKit on this queue.
        if window.pid == ProcessInfo.processInfo.processIdentifier {
            return Drag(target: .own(windowNumber: window.number), origin: window.frame.origin)
        }
        let app = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let windows = Self.attribute(app, kAXWindowsAttribute) as? [AXUIElement],
              let element = windows.first(where: { Self.frame(of: $0).map { Self.matches($0, window.frame) } ?? false })
        else {
            moverLog.info("no movable window for pid \(window.pid)")
            return nil
        }
        AXUIElementSetMessagingTimeout(element, 0.5)
        if Self.attribute(element, "AXFullScreen") as? Bool == true { return nil }
        // With this on (Chrome, Electron), AppKit animates every single move and the window lags.
        let enhanced = Self.attribute(app, Self.enhancedUI) as? Bool == true
        if enhanced { AXUIElementSetAttributeValue(app, Self.enhancedUI as CFString, kCFBooleanFalse) }
        return Drag(target: .accessibility(app: app, window: element), origin: window.frame.origin,
                    enhancedApp: enhanced ? app : nil)
    }

    private func bringToFront(_ target: Target) {
        switch target {
        case .own(let number):
            DispatchQueue.main.async { NSApp.window(withWindowNumber: number)?.orderFrontRegardless() }
        case .accessibility(let app, let window):
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
    }

    private func move(_ target: Target, to position: CGPoint) -> Bool {
        switch target {
        case .own(let number):
            DispatchQueue.main.async {
                guard let window = NSApp.window(withWindowNumber: number),
                      let primary = NSScreen.screens.first else { return }
                // CoreGraphics counts from the top of the primary display, AppKit from its bottom.
                window.setFrameTopLeftPoint(NSPoint(x: position.x, y: primary.frame.maxY - position.y))
            }
            return true
        case .accessibility(_, let element):
            var position = position
            guard let value = AXValueCreate(.cgPoint, &position) else { return false }
            let result = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value)
            // A busy app may time out once; keep following, the next tick catches up.
            return result == .success || result == .cannotComplete
        }
    }

    // MARK: Helpers

    private static let enhancedUI = "AXEnhancedUserInterface"

    struct WindowInfo: Equatable {
        let number: Int
        let pid: pid_t
        let frame: CGRect
    }

    static func topWindow(at point: CGPoint) -> WindowInfo? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        return topWindow(at: point, in: list as? [[String: Any]] ?? [])
    }

    /// Frontmost normal or floating window at `point`. The list is ordered front to back.
    /// Skips the Dock, menus, the menu bar and our own EDR windows (layer 20 and up).
    static func topWindow(at point: CGPoint, in list: [[String: Any]]) -> WindowInfo? {
        for entry in list {
            guard let layer = entry[kCGWindowLayer as String] as? Int, (0..<20).contains(layer),
                  (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let number = entry[kCGWindowNumber as String] as? Int,
                  let pid = entry[kCGWindowOwnerPID as String] as? Int,
                  let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  frame.contains(point) else { continue }
            return WindowInfo(number: number, pid: pid_t(pid), frame: frame)
        }
        return nil
    }

    static func matches(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 2 && abs(a.minY - b.minY) <= 2
            && abs(a.width - b.width) <= 2 && abs(a.height - b.height) <= 2
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        guard let position = attribute(element, kAXPositionAttribute),
              let size = attribute(element, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var frame = CGRect.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &frame.origin),
              AXValueGetValue(size as! AXValue, .cgSize, &frame.size) else { return nil }
        return frame
    }
}
