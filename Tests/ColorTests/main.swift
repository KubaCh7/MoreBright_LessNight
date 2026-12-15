// Color pipeline tests. Run on a Mac (CI):
//   swiftc -O -o colortests MoreBrightLessNight/Color/*.swift Tests/ColorTests/main.swift && ./colortests
// Simulates what macOS does: content (sRGB) → display device values through our profile,
// then what the panel really shows = those device values through the display's own profile.
import AppKit
import CoreImage
import Foundation

var failures = 0
func check(_ ok: Bool, _ message: String) {
    print((ok ? "PASS  " : "FAIL  ") + message)
    if !ok { failures += 1 }
}
func f3(_ v: Double) -> String { String(format: "%.4f", v) }

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
let context = CIContext(options: [.workingColorSpace: linear])

func render(_ c: [Double], from source: CGColorSpace, to destination: CGColorSpace) -> [Double] {
    let color = CIColor(red: c[0], green: c[1], blue: c[2], alpha: 1, colorSpace: source)!
    let image = CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 1))
    var px = [Float](repeating: 0, count: 4)
    context.render(image, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                   format: .RGBAf, colorSpace: destination)
    return px.prefix(3).map(Double.init)
}

func luma(_ c: [Double]) -> Double { 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2] }
func chroma(_ c: [Double]) -> Double {
    let y = luma(c)
    return sqrt(c.reduce(0) { $0 + ($1 - y) * ($1 - y) })
}
func maxDiff(_ a: [Double], _ b: [Double]) -> Double { zip(a, b).map { abs($0 - $1) }.max() ?? 0 }

/// What the viewer sees (linear sRGB) for sRGB content `c` with `profile` installed on a panel
/// that really behaves like `panel`.
func seen(_ c: [Double], profile: CGColorSpace, panel: CGColorSpace) -> [Double] {
    let device = render(c, from: srgb, to: profile).map { min(max($0, 0), 1) }
    return render(device, from: panel, to: linear)
}

let grays: [[Double]] = [0.05, 0.2, 0.4, 0.6, 0.8, 1.0].map { [$0, $0, $0] }
let colors: [[Double]] = [[0.8, 0.2, 0.2], [0.2, 0.7, 0.3], [0.25, 0.35, 0.8], [0.9, 0.8, 0.3],
                          [0.6, 0.45, 0.4], [0.5, 0.55, 0.6], [0.95, 0.75, 0.6]]
let muted: [Double] = [0.6, 0.45, 0.4]
let vivid: [Double] = [0.85, 0.15, 0.1]

func test(name: String, data: Data) {
    print("\n== \(name) (\(data.count) bytes)")
    guard let panel = CGColorSpace(iccData: data as CFData) else {
        check(false, "\(name): CGColorSpace rejects the base profile")
        return
    }
    let sampled = ICC.sample(data)
    let parsed = ICC.parse(data)
    print("      sampled: \(sampled != nil), parsed as matrix/TRC: \(parsed != nil)")
    check(sampled != nil, "\(name): colorimetry can be measured")
    guard let base = sampled ?? parsed else { return }

    func profile(_ data: Data) -> CGColorSpace? { CGColorSpace(iccData: data as CFData) }

    // 1. Neutral profiles must look exactly like the display's own profile.
    for (label, built) in [("matrix s=1", ICC.build(from: base, saturation: 1)),
                           ("LUT s=1 v=0", ICC.buildLUT(from: base, saturation: 1, vibrance: 0))] {
        guard let p = profile(built) else { check(false, "\(name) \(label): profile rejected"); continue }
        var worst = 0.0
        for c in grays + colors {
            worst = max(worst, maxDiff(seen(c, profile: p, panel: panel), seen(c, profile: panel, panel: panel)))
        }
        check(worst < 0.01, "\(name) \(label): no visible change (max error \(f3(worst)))")
    }

    // 2. Saturation: greys, brightness and contrast stay; chroma scales.
    for (label, slider) in [("saturation 0%", 0.0), ("saturation 100%", 1.0)] {
        let s = VibranceProfile.saturation(for: slider)
        guard let p = profile(ICC.build(from: base, saturation: s)) else { check(false, "\(name) \(label): rejected"); continue }
        let grayErr = grays.map { maxDiff(seen($0, profile: p, panel: panel), seen($0, profile: panel, panel: panel)) }.max() ?? 0
        check(grayErr < 0.01, "\(name) \(label): greys unchanged (max error \(f3(grayErr)))")
        let before = seen(muted, profile: panel, panel: panel)
        let after = seen(muted, profile: p, panel: panel)
        let ratio = chroma(after) / max(chroma(before), 1e-6)
        let lumaErr = abs(luma(after) - luma(before)) / max(luma(before), 1e-6)
        check(lumaErr < 0.05, "\(name) \(label): brightness kept (luma change \(f3(lumaErr * 100)) %)")
        if slider < 0.5 {
            check(ratio < 0.2, "\(name) \(label): colors go grey (chroma ×\(f3(ratio)))")
        } else {
            check(ratio > 1.8, "\(name) \(label): colors get stronger (chroma ×\(f3(ratio)))")
        }
    }

    // 3. Vibrance: muted colors move more than vivid ones, greys stay.
    if let p = profile(ICC.buildLUT(from: base, saturation: 1, vibrance: 1)) {
        let grayErr = grays.map { maxDiff(seen($0, profile: p, panel: panel), seen($0, profile: panel, panel: panel)) }.max() ?? 0
        check(grayErr < 0.015, "\(name) vibrance 100%: greys unchanged (max error \(f3(grayErr)))")
        let mutedRatio = chroma(seen(muted, profile: p, panel: panel)) / chroma(seen(muted, profile: panel, panel: panel))
        let vividRatio = chroma(seen(vivid, profile: p, panel: panel)) / chroma(seen(vivid, profile: panel, panel: panel))
        check(mutedRatio > 1.5, "\(name) vibrance 100%: muted colors boosted (chroma ×\(f3(mutedRatio)))")
        check(mutedRatio > vividRatio + 0.2, "\(name) vibrance 100%: vivid colors boosted less (×\(f3(vividRatio)))")
        let before = seen(muted, profile: panel, panel: panel)
        let lumaErr = abs(luma(seen(muted, profile: p, panel: panel)) - luma(before)) / luma(before)
        check(lumaErr < 0.08, "\(name) vibrance 100%: brightness kept (luma change \(f3(lumaErr * 100)) %)")
    } else {
        check(false, "\(name) vibrance LUT profile rejected")
    }
}

// Base profiles: the stock ones and whatever the main display uses.
for path in ["/System/Library/ColorSync/Profiles/sRGB Profile.icc",
             "/System/Library/ColorSync/Profiles/Display P3.icc"] {
    if let data = FileManager.default.contents(atPath: path) {
        test(name: (path as NSString).lastPathComponent, data: data)
    } else {
        print("skip \(path): not found")
    }
}
let main = CGMainDisplayID()
if let data = CGDisplayCopyColorSpace(main).copyICCData() as Data? {
    test(name: "main display", data: data)
}

// 4. Installing on a real display: macOS must adopt the profile, and removing must restore.
print("\n== install on main display \(main)")
func currentHasMarker() -> Bool {
    guard let data = CGDisplayCopyColorSpace(main).copyICCData() as Data? else { return false }
    return data.range(of: Data("MoreBrightLessNight".utf8)) != nil
}
func waitFor(_ condition: () -> Bool, seconds: Double) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if condition() { return true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }
    return condition()
}
if CGDisplayCreateUUIDFromDisplayID(main) == nil {
    print("skip: no display UUID")
} else {
    let vibrance = VibranceProfile(display: main)
    var status: VibranceStatus?
    vibrance.onStatus = { status = $0 }
    vibrance.set(saturation: 1.0, vibrance: 0.5)
    _ = waitFor({ status != nil }, seconds: 15)
    print("      status: \(String(describing: status))")
    check(status == .active, "install: status active")
    check(waitFor(currentHasMarker, seconds: 5), "install: display now uses our profile")
    vibrance.restoreNow()
    check(waitFor({ !currentHasMarker() }, seconds: 5), "install: removing restores the original profile")
}

print("\n\(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")")
exit(failures == 0 ? 0 : 1)
