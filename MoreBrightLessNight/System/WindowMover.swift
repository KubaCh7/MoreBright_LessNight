import AppKit
import ApplicationServices
import Carbon.HIToolbox
import os

private let moverLog = Logger(subsystem: "app.morebrightlessnight", category: "windowmover")

/// Hold fn and move the cursor: the window under it follows, no click needed
/// (BetterTouchTool's "Move windows").
///
/// Only modifier changes are observed (passive NSEvent monitors, nothing is swallowed and no
/// typed keys are seen). While fn is down a timer on a background queue reads the cursor and
/// moves the window through the Accessibility API, so a slow app can't block our UI.
final class WindowMover: ObservableObject {
    /// Cursor travel before a window is grabbed, so fn+key shortcuts don't nudge windows.
    static let threshold: CGFloat = 4

    /// Main thread.
    @Published private(set) var isTrusted = AXIsProcessTrusted()
    private(set) var isRunning = false

    private var monitors: [Any] = []
    private var trustTimer: Timer?

    private let queue = DispatchQueue(label: "MoreBrightLessNight.windowmover", qos: .userInteractive)

    // queue-confined
    private enum Target {
        case accessibility(AXUIElement)
        case own(windowNumber: Int)
    }
    private struct Drag {
        let target: Target
        let origin: CGPoint
    }
    private var timer: DispatchSourceTimer?
    private var startCursor = CGPoint.zero
    private var lastCursor = CGPoint.zero
    private var drag: Drag?

    deinit {
        monitors.forEach(NSEvent.removeMonitor)
        trustTimer?.invalidate()
        timer?.cancel()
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
        queue.async { [weak self] in self?.end() }
    }

    private func flagsChanged(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection([.function, .shift, .control, .option, .command])
        // fn alone. Arrow and F keys also carry .function, hence the key code check.
        if event.keyCode == UInt16(kVK_Function), flags == .function {
            queue.async { [weak self] in self?.begin() }
        } else {
            queue.async { [weak self] in self?.end() }
        }
    }

    // MARK: Queue

    private func begin() {
        end()
        guard let cursor = CGEvent(source: nil)?.location else { return }
        startCursor = cursor
        lastCursor = cursor
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(8), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
    }

    private func end() {
        timer?.cancel()
        timer = nil
        drag = nil
    }

    private func tick() {
        // The release event can get lost (password fields), so ask for the key state too.
        // A pressed mouse button means the user is dragging something themselves.
        guard CGEventSource.flagsState(.combinedSessionState).contains(.maskSecondaryFn),
              !CGEventSource.buttonState(.combinedSessionState, button: .left),
              let cursor = CGEvent(source: nil)?.location else { return end() }
        guard cursor != lastCursor else { return }
        lastCursor = cursor

        if drag == nil {
            guard hypot(cursor.x - startCursor.x, cursor.y - startCursor.y) >= Self.threshold else { return }
            guard let grabbed = grabWindow(at: startCursor) else { return end() }
            drag = grabbed
        }
        guard let drag else { return }
        let position = CGPoint(x: drag.origin.x + cursor.x - startCursor.x,
                               y: drag.origin.y + cursor.y - startCursor.y)
        if !move(drag.target, to: position) { end() }
    }

    private func grabWindow(at point: CGPoint) -> Drag? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        guard let window = Self.topWindow(at: point, in: list as? [[String: Any]] ?? []) else { return nil }

        if window.pid == ProcessInfo.processInfo.processIdentifier {
            // Accessibility calls to ourselves would run AppKit on this queue.
            DispatchQueue.main.async { NSApp.window(withWindowNumber: window.number)?.orderFrontRegardless() }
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
        AXUIElementPerformAction(element, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        return Drag(target: .accessibility(element), origin: window.frame.origin)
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
        case .accessibility(let element):
            var position = position
            guard let value = AXValueCreate(.cgPoint, &position) else { return false }
            let result = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value)
            // A busy app may time out once; keep following, the next tick catches up.
            return result == .success || result == .cannotComplete
        }
    }

    // MARK: Helpers

    struct WindowInfo: Equatable {
        let number: Int
        let pid: pid_t
        let frame: CGRect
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
