import Foundation

/// Follows the EDR headroom macOS reports, but rides out short dips.
///
/// Rises immediately. A drop is only followed once it has lasted `hold` seconds, so the
/// brief dips macOS reports during ⌘Tab, Space swipes or window animations don't flash the
/// screen down to ~600 nit. Pure value type so it can be tested without a display.
struct HeadroomFollower {
    let hold: TimeInterval
    private(set) var value: Double
    private var dipSince: Date?

    init(hold: TimeInterval, initial: Double = 1) {
        self.hold = hold
        value = initial
    }

    /// Returns true when `value` changed.
    @discardableResult
    mutating func update(current: Double, now: Date) -> Bool {
        if current >= value - 0.01 {
            let changed = abs(current - value) > 0.01
            value = current
            dipSince = nil
            return changed
        }
        guard let since = dipSince else {
            dipSince = now
            return false
        }
        guard now.timeIntervalSince(since) >= hold else { return false }
        value = current
        dipSince = nil
        return true
    }

    mutating func reset(to current: Double) {
        value = current
        dipSince = nil
    }

    var isHoldingDip: Bool { dipSince != nil }
}
