import AppKit
import ColorSync
import CoreImage
import os

private let vibranceLog = Logger(subsystem: "MoreBrightLessNight", category: "vibrance")

/// Digital vibrance via the display's ICC profile.
///
/// macOS has no public API for a display color matrix, but ColorSync lets an app install a
/// custom profile for a display. We take the display's own profile (its colorants and tone
/// curves) and replace its primaries with `M · S⁻¹`, where `S` is a saturation matrix in
/// linear light (`out = s·c + (1-s)·luma`). Every color on screen is then converted through
/// `S · M⁻¹`, i.e. saturated by `s`, white and grey stay put. The tone curves are copied
/// as they are, so the transfer-table boost and the gamma/contrast curves are untouched.
///
/// The profile is removed again when the app quits or the display goes away.
enum VibranceStatus: Equatable {
    case off, active, failed(String)
}

final class VibranceProfile {
    /// Slider position 0...1 → saturation. 0.5 = neutral (NVIDIA: 50 %).
    static let neutral = 0.5
    static func isNeutral(_ value: Double) -> Bool { abs(value - neutral) < 0.005 }

    /// Slider 0 % = grey, 50 % = unchanged, 100 % = 3× saturation.
    static func profileSaturation(for value: Double, inverted: Bool) -> Double {
        let s = saturation(for: value)
        return inverted ? 1 / s : s
    }

    static func saturation(for value: Double) -> Double {
        value <= neutral ? max(0.05, value / neutral) : 1 + (value - neutral) / neutral * 2.0
    }

    private let display: CGDirectDisplayID
    private let queue = DispatchQueue(label: "MoreBrightLessNight.vibrance", qos: .utility)
    private var pending: DispatchWorkItem? // main thread
    /// Called on the main thread after each attempt.
    var onStatus: ((VibranceStatus) -> Void)?

    // queue-confined
    private var installedURL: URL?
    private var baseData: Data?
    private var baseParsed: ICC.Base?
    private var previousCustom: URL?
    private var capturedPrevious = false
    private var counter = 0

    init(display: CGDirectDisplayID) {
        self.display = display
    }

    /// Main thread. Debounced, because installing a profile makes the display re-sync.
    /// `inverted`: the panel applies the profile the other way round (built-in / EDR panels,
    /// seen on a MacBook Pro XDR: 0 % got more colorful, 100 % greyer), so we hand it 1/s.
    func set(saturation: Double, inverted: Bool = false) {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.apply(saturation: saturation, inverted: inverted)
        }
        pending = work
        queue.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// Main thread. A profile of ours left behind by a crash or force quit: remove it, so a
    /// neutral slider really means the display's own profile. Also deletes stray files.
    func removeLeftover() {
        queue.async { [self] in
            guard let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue() else { return }
            if let url = customURL(in: deviceInfo(uuid)), isOurs(url) {
                vibranceLog.info("display \(self.display): removing leftover profile \(url.lastPathComponent, privacy: .public)")
                if setCustom(kCFNull as Any, uuid: uuid) { report(.off) }
            }
            let prefix = "Vibrance-\(display)-"
            if let files = try? FileManager.default.contentsOfDirectory(at: Self.directory, includingPropertiesForKeys: nil) {
                for file in files where file.lastPathComponent.hasPrefix(prefix) && file != installedURL {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
    }

    func restoreNow() {
        pending?.cancel()
        pending = nil
        queue.sync { uninstall() }
    }

    // MARK: queue

    private func report(_ status: VibranceStatus) {
        DispatchQueue.main.async { [weak self] in self?.onStatus?(status) }
    }

    private func apply(saturation: Double, inverted: Bool) {
        guard !Self.isNeutral(saturation) else {
            uninstall()
            report(.off)
            return
        }
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue() else {
            report(.failed("Display has no ColorSync ID"))
            return
        }
        let info = deviceInfo(uuid)
        if !capturedPrevious {
            capturedPrevious = true
            previousCustom = customURL(in: info).flatMap { isOurs($0) ? nil : $0 }
        }
        if baseData == nil {
            baseData = baseProfileData(info)
        }
        if baseParsed == nil {
            // Measure what the CMM really does with the display's own profile, so only the
            // saturation changes and brightness, contrast and gamut stay as they are.
            baseParsed = baseData.flatMap { ICC.sample($0) ?? ICC.parse($0) }
            if baseParsed == nil { vibranceLog.error("display \(self.display): could not read the display profile, using sRGB") }
        }
        let base = baseParsed ?? ICC.srgb
        let data = ICC.build(from: base, saturation: Self.profileSaturation(for: saturation, inverted: inverted))
        guard CGColorSpace(iccData: data as CFData) != nil else {
            report(.failed("Generated profile was rejected by macOS"))
            return
        }
        guard let url = write(data) else {
            report(.failed("Could not write the profile file"))
            return
        }
        if install(url, uuid: uuid) {
            if let old = installedURL, old != url { try? FileManager.default.removeItem(at: old) }
            installedURL = url
            report(.active)
        } else {
            try? FileManager.default.removeItem(at: url)
            report(.failed("macOS refused to apply the profile to this display"))
        }
    }

    private func uninstall() {
        guard installedURL != nil || capturedPrevious else { return }
        if let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue() {
            _ = setCustom(previousCustom.map { $0 as Any } ?? kCFNull as Any, uuid: uuid)
        }
        if let url = installedURL { try? FileManager.default.removeItem(at: url) }
        installedURL = nil
        capturedPrevious = false
        previousCustom = nil
    }

    private func install(_ url: URL, uuid: CFUUID) -> Bool {
        let ok = setCustom(url as Any, uuid: uuid)
        if !ok { vibranceLog.error("display \(self.display) ColorSyncDeviceSetCustomProfiles failed") }
        return ok
    }

    private func setCustom(_ value: Any, uuid: CFUUID) -> Bool {
        guard let deviceClass = Self.constant("kColorSyncDisplayDeviceClass"),
              let defaultID = Self.constant("kColorSyncDeviceDefaultProfileID") else { return false }
        let dict = [defaultID as String: value] as NSDictionary
        return ColorSyncDeviceSetCustomProfiles(deviceClass, uuid, dict as CFDictionary)
    }

    private func deviceInfo(_ uuid: CFUUID) -> [String: Any] {
        guard let deviceClass = Self.constant("kColorSyncDisplayDeviceClass"),
              let info = ColorSyncDeviceCopyDeviceInfo(deviceClass, uuid)?.takeRetainedValue() as? [String: Any]
        else { return [:] }
        return info
    }

    private func customURL(in info: [String: Any]) -> URL? {
        guard let key = Self.constant("kColorSyncCustomProfiles") as String?,
              let defaultID = Self.constant("kColorSyncDeviceDefaultProfileID") as String?,
              let custom = info[key] as? [String: Any] else { return nil }
        return custom[defaultID] as? URL
    }

    /// The profile the display uses without us: the user's custom one if any, else the factory one.
    private func baseProfileData(_ info: [String: Any]) -> Data? {
        if let url = customURL(in: info), !isOurs(url), let data = try? Data(contentsOf: url) { return data }
        if let factoryKey = Self.constant("kColorSyncFactoryProfiles") as String?,
           let defaultID = Self.constant("kColorSyncDeviceDefaultProfileID") as String?,
           let urlKey = Self.constant("kColorSyncDeviceProfileURL") as String?,
           let factory = info[factoryKey] as? [String: Any],
           let entry = factory[defaultID] as? [String: Any],
           let url = entry[urlKey] as? URL,
           let data = try? Data(contentsOf: url) {
            return data
        }
        // Last resort: what the display uses right now, unless that is our own profile.
        if let data = CGDisplayCopyColorSpace(display).copyICCData() as Data?,
           !Self.isOurProfile(data) {
            return data
        }
        return nil
    }

    /// Our profiles carry "MoreBrightLessNight" in the copyright tag (ASCII in v2, UTF-16 in v4).
    static func isOurProfile(_ data: Data) -> Bool {
        let marker = "MoreBrightLessNight"
        if data.range(of: Data(marker.utf8)) != nil { return true }
        var utf16 = Data()
        for unit in marker.utf16 { utf16.append(UInt8(unit >> 8)); utf16.append(UInt8(unit & 255)) }
        return data.range(of: utf16) != nil
    }

    private static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MoreBrightLessNight/Profiles", isDirectory: true)
    }

    private func isOurs(_ url: URL) -> Bool { url.path.hasPrefix(Self.directory.path) }

    private func write(_ data: Data) -> URL? {
        counter += 1
        let dir = Self.directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("Vibrance-\(display)-\(Int(Date().timeIntervalSince1970))-\(counter).icc")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            vibranceLog.error("could not write profile: \(error.localizedDescription)")
            return nil
        }
    }

    /// ColorSync's string constants, looked up by name so it works however Swift imports them.
    private static func constant(_ name: String) -> CFString? {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil } // RTLD_DEFAULT
        return symbol.assumingMemoryBound(to: CFString?.self).pointee
    }
}

// MARK: - Minimal ICC v2 matrix/TRC reader and writer

enum ICC {
    struct Base {
        var white: [Double]
        var colorants: [[Double]] // R, G, B (XYZ, D50)
        var curves: [Data]        // rTRC, gTRC, bTRC tag data, copied verbatim
    }

    /// sRGB primaries adapted to D50, gamma 2.2. Used when the profile isn't matrix/TRC.
    static let srgb = Base(
        white: [0.9642, 1.0, 0.8249],
        colorants: [[0.4360747, 0.2225045, 0.0139322],
                    [0.3850649, 0.7168786, 0.0971045],
                    [0.1430804, 0.0606169, 0.7141733]],
        curves: Array(repeating: curv(gamma: 2.2), count: 3)
    )

    static func curv(gamma: Double) -> Data {
        var d = Data("curv".utf8)
        d.append(u32(0)); d.append(u32(1))
        d.append(u16(UInt16((gamma * 256).rounded())))
        return d
    }

    /// Colorants and tone curves of whatever the display profile really does, measured through
    /// ColorSync/CoreImage: the primaries from pure R/G/B, each channel's curve from a ramp.
    static func sample(_ data: Data) -> Base? {
        guard let source = CGColorSpace(iccData: data as CFData),
              let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) else { return nil }
        let context = CIContext(options: [.workingColorSpace: linear, .outputColorSpace: linear])

        func convert(_ r: Double, _ g: Double, _ b: Double) -> [Double]? {
            guard let color = CIColor(red: r, green: g, blue: b, alpha: 1, colorSpace: source) else { return nil }
            let image = CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 1))
            var px = [Float](repeating: 0, count: 4)
            context.render(image, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                           format: .RGBAf, colorSpace: linear)
            guard px.allSatisfy({ $0.isFinite }) else { return nil }
            return [Double(px[0]), Double(px[1]), Double(px[2])]
        }

        // linear sRGB → XYZ (D50, Bradford)
        let toXYZ: [[Double]] = [[0.4360747, 0.3850649, 0.1430804],
                                 [0.2225045, 0.7168786, 0.0606169],
                                 [0.0139322, 0.0971045, 0.7141733]]
        func xyz(_ c: [Double]) -> [Double] {
            (0..<3).map { toXYZ[$0][0] * c[0] + toXYZ[$0][1] * c[1] + toXYZ[$0][2] * c[2] }
        }

        var colorants: [[Double]] = []
        var curves: [Data] = []
        let steps = 128
        for ch in 0..<3 {
            var full = [0.0, 0.0, 0.0]; full[ch] = 1
            guard let primary = convert(full[0], full[1], full[2]) else { return nil }
            let norm = primary.reduce(0) { $0 + $1 * $1 }
            guard norm > 1e-6 else { return nil }
            var ramp: [Double] = []
            for k in 0..<steps {
                let v = Double(k) / Double(steps - 1)
                var input = [0.0, 0.0, 0.0]; input[ch] = v
                guard let out = convert(input[0], input[1], input[2]) else { return nil }
                let f = (0..<3).reduce(0) { $0 + out[$1] * primary[$1] } / norm
                ramp.append(min(max(f, 0), 1))
            }
            ramp[0] = 0; ramp[steps - 1] = 1
            for i in 1..<steps { ramp[i] = max(ramp[i], ramp[i - 1]) }
            var d = Data("curv".utf8)
            d.append(u32(0)); d.append(u32(UInt32(steps)))
            for f in ramp { d.append(u16(UInt16((f * 65535).rounded()))) }
            colorants.append(xyz(primary))
            curves.append(d)
        }
        let white = (0..<3).map { colorants[0][$0] + colorants[1][$0] + colorants[2][$0] }
        guard white[1] > 0.5 else { return nil }
        return Base(white: white, colorants: colorants, curves: curves)
    }

    static func parse(_ data: Data) -> Base? {
        let b = [UInt8](data)
        guard b.count > 132, String(bytes: b[36..<40], encoding: .ascii) == "acsp" else { return nil }
        let count = Int(read32(b, 128))
        guard count > 0, count < 200, 132 + count * 12 <= b.count else { return nil }
        var tags: [String: Data] = [:]
        for i in 0..<count {
            let at = 132 + i * 12
            guard let sig = String(bytes: b[at..<at + 4], encoding: .ascii) else { continue }
            let offset = Int(read32(b, at + 4)), size = Int(read32(b, at + 8))
            guard offset >= 0, size > 0, offset + size <= b.count else { continue }
            tags[sig] = Data(b[offset..<offset + size])
        }
        func xyz(_ sig: String) -> [Double]? {
            guard let d = tags[sig], d.count >= 20 else { return nil }
            let t = [UInt8](d)
            return (0..<3).map { Double(Int32(bitPattern: read32(t, 8 + $0 * 4))) / 65536 }
        }
        guard let r = xyz("rXYZ"), let g = xyz("gXYZ"), let bl = xyz("bXYZ"),
              let rc = tags["rTRC"], let gc = tags["gTRC"], let bc = tags["bTRC"] else { return nil }
        return Base(white: xyz("wtpt") ?? srgb.white, colorants: [r, g, bl], curves: [rc, gc, bc])
    }

    static func build(from base: Base, saturation s: Double) -> Data {
        // M: columns are the colorants. l = luminance row (Y of each colorant).
        let l = base.colorants.map { $0[1] }
        let sumL = l.reduce(0, +)
        // S⁻¹ = 1/s · (I - (1-s)/(s + (1-s)·Σl) · 1·lᵀ)   (Sherman–Morrison)
        let k = (1 - s) / (s + (1 - s) * sumL)
        var sInv = [[Double]](repeating: [0, 0, 0], count: 3)
        for i in 0..<3 {
            for j in 0..<3 { sInv[i][j] = ((i == j ? 1 : 0) - k * l[j]) / s }
        }
        // M' = M · S⁻¹; column j of M' is the new colorant j.
        var colorants = [[Double]](repeating: [0, 0, 0], count: 3)
        for j in 0..<3 {
            for i in 0..<3 {
                colorants[j][i] = (0..<3).reduce(0) { $0 + base.colorants[$1][i] * sInv[$1][j] }
            }
        }

        return assemble(base: base, colorants: colorants, extra: [])
    }

    private static func assemble(base: Base, colorants: [[Double]]?, version: UInt32 = 0x0240_0000,
                                 extra: [(String, Data)]) -> Data {
        let v4 = version >= 0x0400_0000
        var tags: [(String, Data)] = [
            ("desc", v4 ? mluc("MoreBright_ClearNight Color") : desc("MoreBright_ClearNight Color")),
            ("cprt", v4 ? mluc("Generated by MoreBrightLessNight (MoreBright_ClearNight)")
                        : text("Generated by MoreBrightLessNight (MoreBright_ClearNight)")),
            ("wtpt", xyz(v4 ? [0.9642, 1.0, 0.8249] : base.white)),
        ]
        if let colorants {
            tags += [
                ("rXYZ", xyz(colorants[0])),
                ("gXYZ", xyz(colorants[1])),
                ("bXYZ", xyz(colorants[2])),
                ("rTRC", base.curves[0]),
                ("gTRC", base.curves[1]),
                ("bTRC", base.curves[2]),
            ]
        }
        tags += extra
        var table = u32(UInt32(tags.count))
        var body = Data()
        let bodyStart = 128 + 4 + tags.count * 12
        var offsets: [Data: (Int, Int)] = [:] // identical tag data is stored once
        for (sig, data) in tags {
            let at: Int
            if let shared = offsets[data] {
                at = shared.0
            } else {
                at = bodyStart + body.count
                offsets[data] = (at, data.count)
                body.append(data)
                while body.count % 4 != 0 { body.append(0) }
            }
            table.append(Data(sig.utf8))
            table.append(u32(UInt32(at)))
            table.append(u32(UInt32(data.count)))
        }

        var header = Data(count: 128)
        func put(_ offset: Int, _ bytes: Data) { header.replaceSubrange(offset..<offset + bytes.count, with: bytes) }
        put(0, u32(UInt32(128 + table.count + body.count)))
        put(8, u32(version))
        put(12, Data("mntr".utf8)); put(16, Data("RGB ".utf8)); put(20, Data("XYZ ".utf8))
        put(36, Data("acsp".utf8)); put(40, Data("APPL".utf8))
        put(68, u32(0x0000_F6D6)); put(72, u32(0x0001_0000)); put(76, u32(0x0000_D32D)) // D50
        put(80, Data("mbln".utf8))
        return header + table + body
    }

    // MARK: helpers

    fileprivate static func read32(_ b: [UInt8], _ at: Int) -> UInt32 {
        UInt32(b[at]) << 24 | UInt32(b[at + 1]) << 16 | UInt32(b[at + 2]) << 8 | UInt32(b[at + 3])
    }

    private static func u32(_ v: UInt32) -> Data { Data([UInt8(v >> 24 & 255), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)]) }
    private static func u16(_ v: UInt16) -> Data { Data([UInt8(v >> 8), UInt8(v & 255)]) }

    private static func xyz(_ v: [Double]) -> Data {
        var d = Data("XYZ ".utf8)
        d.append(u32(0))
        for x in v { d.append(u32(UInt32(bitPattern: Int32((x * 65536).rounded())))) }
        return d
    }

    private static func text(_ s: String) -> Data {
        var d = Data("text".utf8)
        d.append(u32(0))
        d.append(Data(s.utf8)); d.append(0)
        return d
    }

    private static func mluc(_ s: String) -> Data {
        let utf16 = Array(s.utf16)
        var d = Data("mluc".utf8)
        d.append(u32(0)); d.append(u32(1)); d.append(u32(12))
        d.append(Data("enUS".utf8))
        d.append(u32(UInt32(utf16.count * 2))); d.append(u32(28))
        for unit in utf16 { d.append(u16(unit)) }
        return d
    }

    private static func desc(_ s: String) -> Data {
        var d = Data("desc".utf8)
        d.append(u32(0))
        d.append(u32(UInt32(s.utf8.count + 1)))
        d.append(Data(s.utf8)); d.append(0)
        d.append(u32(0)); d.append(u32(0)) // unicode language code and count
        d.append(u16(0)); d.append(0)      // scriptcode code and count
        d.append(Data(count: 67))
        return d
    }
}
