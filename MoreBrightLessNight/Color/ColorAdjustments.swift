import Foundation

/// Brightness / contrast / gamma for one channel, in slider units.
struct ChannelAdjustment: Codable, Equatable {
    /// -1...1, 0 = unchanged. ±1 shifts the curve by ±0.3 of full scale.
    var brightness: Double = 0
    /// -1...1, 0 = unchanged. Scales the curve around mid-grey by 0.4×...1.6×.
    var contrast: Double = 0
    /// 0.4...2.5, 1 = unchanged. Above 1 lifts the mid-tones.
    var gamma: Double = 1

    static let gammaRange: ClosedRange<Double> = 0.4...2.5

    var isIdentity: Bool {
        abs(brightness) < 0.0005 && abs(contrast) < 0.0005 && abs(gamma - 1) < 0.0005
    }

    func evaluate(_ value: Double) -> Double {
        var y = max(0, value)
        let g = min(max(gamma, Self.gammaRange.lowerBound), Self.gammaRange.upperBound)
        y = pow(y, 1 / g)
        y = (y - 0.5) * (1 + contrast * 0.6) + 0.5
        y += brightness * 0.3
        return y
    }
}

enum ColorChannel: Int, CaseIterable, Identifiable {
    case all, red, green, blue
    var id: Int { rawValue }
}

/// What the user dialed in for one display. Master applies to all channels, then each
/// channel's own adjustment on top (like the NVIDIA control panel's "All channels" and
/// per-channel views). Stored per physical display, so it survives unplugging and replugging.
struct ColorAdjustments: Codable, Equatable {
    var master = ChannelAdjustment()
    var red = ChannelAdjustment()
    var green = ChannelAdjustment()
    var blue = ChannelAdjustment()
    /// Saturation: every color moves away from grey equally. 0...1, 0.5 = unchanged.
    var saturation: Double = VibranceProfile.neutral
    /// Vibrance: muted colors are boosted more than already saturated ones. 0...1, 0.5 = unchanged.
    var vibrance: Double = VibranceProfile.neutral

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        master = try c.decodeIfPresent(ChannelAdjustment.self, forKey: .master) ?? ChannelAdjustment()
        red = try c.decodeIfPresent(ChannelAdjustment.self, forKey: .red) ?? ChannelAdjustment()
        green = try c.decodeIfPresent(ChannelAdjustment.self, forKey: .green) ?? ChannelAdjustment()
        blue = try c.decodeIfPresent(ChannelAdjustment.self, forKey: .blue) ?? ChannelAdjustment()
        saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? VibranceProfile.neutral
        vibrance = try c.decodeIfPresent(Double.self, forKey: .vibrance) ?? VibranceProfile.neutral
    }

    var vibranceIsNeutral: Bool { VibranceProfile.isNeutral(vibrance) && VibranceProfile.isNeutral(saturation) }

    /// Only the tone curves (what the transfer table carries).
    var curvesAreIdentity: Bool {
        master.isIdentity && red.isIdentity && green.isIdentity && blue.isIdentity
    }

    var isIdentity: Bool { curvesAreIdentity && vibranceIsNeutral }

    /// Same curves with vibrance reset, so vibrance changes don't touch the transfer table.
    var curvesOnly: ColorAdjustments {
        var copy = self
        copy.vibrance = VibranceProfile.neutral
        copy.saturation = VibranceProfile.neutral
        return copy
    }

    subscript(channel: ColorChannel) -> ChannelAdjustment {
        get {
            switch channel {
            case .all: return master
            case .red: return red
            case .green: return green
            case .blue: return blue
            }
        }
        set {
            switch channel {
            case .all: master = newValue
            case .red: red = newValue
            case .green: green = newValue
            case .blue: blue = newValue
            }
        }
    }

    /// Output for a table value `v` (0...1) on channel 0 = R, 1 = G, 2 = B.
    func evaluate(_ v: Float, channel index: Int) -> Float {
        let own: ChannelAdjustment
        switch index {
        case 0: own = red
        case 1: own = green
        default: own = blue
        }
        let y = own.evaluate(master.evaluate(Double(v)))
        return Float(min(max(y, 0), 1))
    }

    static func load(key: String, defaults: UserDefaults = .standard) -> ColorAdjustments {
        guard let data = defaults.data(forKey: "colorAdjust.\(key)"),
              let saved = try? JSONDecoder().decode(ColorAdjustments.self, from: data) else {
            return ColorAdjustments()
        }
        return saved
    }

    func save(key: String, defaults: UserDefaults = .standard) {
        if isIdentity {
            defaults.removeObject(forKey: "colorAdjust.\(key)")
        } else if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: "colorAdjust.\(key)")
        }
    }
}
