import CoreGraphics
import Foundation
import QuartzCore
import os

/// Boost through the display's transfer table, the way BetterDisplay ("color table"),
/// Lunar and BrightIntosh do it by default.
///
/// While EDR is engaged (kept alive by a 1×1 trigger window), the display pipeline accepts
/// transfer-table values above 1.0. Scaling the current table by `k` gives, for a power-law
/// encoding, `(k·x)^γ = k^γ · x^γ`: a pure linear gain of `k^γ` on every channel. So hue and
/// white point stay put, and whatever the system already had in the table is preserved.
///
/// Unlike the full-screen multiply overlay, the table is applied in the display pipeline, so
/// window animations (⌘Tab, Space swipes, Mission Control) can't drop the boost.
/// macOS resets transfer tables when the process exits, so a crash leaves nothing behind.
final class GammaBoost {
    private static let tableSize: UInt32 = 256
    private static let gamma: Double = 2.2
    private static let rampDuration: CFTimeInterval = 0.2
    private static let driftTolerance: CGGammaValue = 0.003

    private let display: CGDirectDisplayID
    private let queue = DispatchQueue(label: "MoreBrightLessNight.gamma", qos: .userInteractive)

    typealias Tables = (r: [CGGammaValue], g: [CGGammaValue], b: [CGGammaValue])

    // queue-confined
    /// The system's table, captured before we first touched it.
    private var base: Tables?
    /// `base` with the user's color adjustments applied; the boost factor multiplies this.
    private var adjusted: Tables?
    private var adjustments = ColorAdjustments()
    private var wanted: Float = 1
    private var headroomEncoded: Float = 1
    /// True while the display carries a table written by us (boost and/or adjustments).
    private var owning = false
    private var currentFactor: Float = 1
    private var targetFactor: Float = 1
    private var rampFrom: Float = 1
    private var rampStart: CFTimeInterval = 0
    private var rampTimer: DispatchSourceTimer?
    private var integrityTimer: DispatchSourceTimer?

    init(display: CGDirectDisplayID) {
        self.display = display
    }

    deinit {
        let display = display
        let base = base
        rampTimer?.cancel()
        integrityTimer?.cancel()
        if let base, owning { Self.write(display, base, factor: 1) }
    }

    /// Main thread. `gain` is the linear gain wanted on screen, `headroom` the EDR headroom
    /// macOS grants right now.
    ///
    /// No channel may exceed the headroom: True Tone / Night Shift / calibration make the
    /// red (and green) curve end higher than blue, so pushing past the headroom clips the
    /// warm channels first and white turns blue. The factor is capped so the highest
    /// channel lands exactly at the headroom, keeping every channel ratio intact.
    func setGain(_ gain: Double, headroom: Double, animated: Bool) {
        let wantedFactor = Float(pow(max(1, gain), 1 / Self.gamma))
        let headroomFactor = headroom >= 1.05 ? Float(pow(headroom, 1 / Self.gamma)) : 1
        queue.async { [self] in
            wanted = wantedFactor
            headroomEncoded = headroomFactor
            refresh(animated: animated)
        }
    }

    /// Main thread. Color curves chosen by the user; applied under the boost, also at 1×.
    func setAdjustments(_ new: ColorAdjustments) {
        queue.async { [self] in
            guard new != adjustments else { return }
            adjustments = new
            refresh(animated: true)
        }
    }

    /// Puts the original table back right away. Used on teardown and when switching technique.
    func restoreNow() {
        queue.sync {
            stopRamp()
            stopIntegrity()
            releaseTable()
            targetFactor = 1
        }
    }

    /// Main thread. Something (a ColorSync profile change) may have replaced the table:
    /// check now and a little later, instead of waiting for the 2 s integrity timer.
    func recheckSoon() {
        for delay in [0.05, 0.3, 1.0] {
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.checkIntegrity() }
        }
    }

    // MARK: queue

    private func refresh(animated: Bool) {
        guard wanted > 1.0001 || !adjustments.curvesAreIdentity else {
            stopRamp()
            stopIntegrity()
            releaseTable()
            targetFactor = 1
            return
        }
        // Take a fresh copy of the system table whenever we start owning it, so changes the
        // system made in between (ColorSync, display reconfiguration) are respected.
        if !owning {
            captureBase()
            guard base != nil else { return }
            owning = true
        }
        rebuildAdjusted()
        guard let adjusted else { return }
        let topOfTable = max(adjusted.r.last ?? 1, adjusted.g.last ?? 1, adjusted.b.last ?? 1, 0.01)
        let factor = max(1, min(wanted, headroomEncoded / topOfTable))
        targetFactor = factor
        if animated, abs(factor - currentFactor) > 0.001 {
            rampFrom = currentFactor
            rampStart = CACurrentMediaTime()
            startRamp()
        } else {
            if abs(factor - currentFactor) > 0.001 { stopRamp() }
            apply(factor)
            settle()
        }
    }

    /// Puts the captured system table back and stops owning the display.
    private func releaseTable() {
        if owning, let base {
            Self.write(display, base, factor: 1)
        }
        owning = false
        currentFactor = 1
        base = nil
        adjusted = nil
    }

    private func rebuildAdjusted() {
        guard let base else { return }
        let a = adjustments
        let n = base.r.count
        var out: Tables = (base.r, base.g, base.b)
        for i in 0..<n {
            out.r[i] = a.evaluate(base.r[i], channel: 0)
            out.g[i] = a.evaluate(base.g[i], channel: 1)
            out.b[i] = a.evaluate(base.b[i], channel: 2)
        }
        adjusted = out
    }

    private func captureBase() {
        var r = [CGGammaValue](repeating: 0, count: Int(Self.tableSize))
        var g = r
        var b = r
        var count: UInt32 = 0
        guard CGGetDisplayTransferByTable(display, Self.tableSize, &r, &g, &b, &count) == .success, count > 1 else {
            overlayLog.error("display \(self.display) CGGetDisplayTransferByTable failed")
            base = nil
            return
        }
        let n = Int(count)
        base = (Array(r.prefix(n)), Array(g.prefix(n)), Array(b.prefix(n)))
    }

    private func apply(_ factor: Float) {
        guard let adjusted else { return }
        if Self.write(display, adjusted, factor: factor) {
            currentFactor = factor
        } else {
            overlayLog.error("display \(self.display) CGSetDisplayTransferByTable failed")
        }
    }

    @discardableResult
    private static func write(_ display: CGDirectDisplayID, _ tables: Tables, factor: Float) -> Bool {
        var r = tables.r.map { $0 * factor }
        var g = tables.g.map { $0 * factor }
        var b = tables.b.map { $0 * factor }
        return CGSetDisplayTransferByTable(display, UInt32(r.count), &r, &g, &b) == .success
    }

    private func startRamp() {
        guard rampTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.rampTick() }
        rampTimer = timer
        timer.resume()
    }

    private func stopRamp() {
        rampTimer?.cancel()
        rampTimer = nil
    }

    private func rampTick() {
        let progress = Float(min(1, (CACurrentMediaTime() - rampStart) / Self.rampDuration))
        let remaining = 1 - progress
        let eased = 1 - remaining * remaining * remaining // ease-out cubic
        apply(rampFrom + (targetFactor - rampFrom) * eased)
        if progress >= 1 {
            stopRamp()
            settle()
        }
    }

    private func settle() {
        if owning {
            startIntegrity()
        } else {
            stopIntegrity()
        }
    }

    /// Every 2 s: if someone replaced the table (ColorSync, display reconfiguration, another
    /// app), take the new table as the base and apply the boost on top again.
    private func startIntegrity() {
        guard integrityTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: .seconds(2), leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in self?.checkIntegrity() }
        integrityTimer = timer
        timer.resume()
    }

    private func stopIntegrity() {
        integrityTimer?.cancel()
        integrityTimer = nil
    }

    private func checkIntegrity() {
        guard rampTimer == nil, owning, let adjusted,
              let lastR = adjusted.r.last, let lastG = adjusted.g.last, let lastB = adjusted.b.last else { return }
        var r = [CGGammaValue](repeating: 0, count: Int(Self.tableSize))
        var g = r
        var b = r
        var count: UInt32 = 0
        guard CGGetDisplayTransferByTable(display, Self.tableSize, &r, &g, &b, &count) == .success, count > 1 else { return }
        let last = Int(count) - 1
        // All three channels: Night Shift / True Tone may change only some of them.
        let drift = max(abs(r[last] - lastR * currentFactor),
                        abs(g[last] - lastG * currentFactor),
                        abs(b[last] - lastB * currentFactor))
        guard drift > Self.driftTolerance else { return }
        let actual = r[last]
        let expected = lastR * currentFactor
        overlayLog.info("display \(self.display) transfer table replaced (last \(actual, format: .fixed(precision: 3)), expected \(expected, format: .fixed(precision: 3))), re-applying")
        let n = Int(count)
        self.base = (Array(r.prefix(n)), Array(g.prefix(n)), Array(b.prefix(n)))
        rebuildAdjusted()
        apply(currentFactor)
    }
}
