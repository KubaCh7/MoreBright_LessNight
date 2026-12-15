import SwiftUI

/// Color tab: per-display brightness / contrast / gamma, master or per channel.
/// Everything is saved for that physical display and comes back after replugging it.
struct ColorSettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var selectedID: CGDirectDisplayID?
    @State private var channel: ColorChannel = .all

    private var screen: ScreenController? {
        model.screens.first { $0.displayID == selectedID } ?? model.screens.first
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if model.screens.isEmpty {
                    Text("No displays found").foregroundStyle(.secondary)
                } else if let screen {
                    DisplayChooser(selectedID: Binding(
                        get: { screen.displayID },
                        set: { selectedID = $0 }
                    ))
                    ColorControls(screen: screen, channel: $channel)
                }
            }
            .padding(20)
        }
    }
}

private struct DisplayChooser: View {
    @EnvironmentObject private var model: AppModel
    @Binding var selectedID: CGDirectDisplayID

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle(number: 1, title: "Display")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(model.screens) { screen in
                        let selected = screen.displayID == selectedID
                        Button { selectedID = screen.displayID } label: {
                            VStack(spacing: 6) {
                                Image(systemName: "display")
                                    .font(.system(size: 26))
                                    .symbolRenderingMode(.hierarchical)
                                Text(verbatim: screen.name)
                                    .font(.caption)
                                    .lineLimit(1)
                                if !screen.colorAdjustments.isIdentity {
                                    Text("Customized")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(minWidth: 110)
                            .padding(.vertical, 10)
                            .padding(.horizontal, 8)
                            .foregroundStyle(selected ? Color.accentColor : Color.primary)
                            .background {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(selected ? Color.accentColor.opacity(0.15) : Color.primary.opacity(0.05))
                            }
                            .overlay {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 1.5)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
        }
    }
}

private struct SectionTitle: View {
    let number: Int
    let title: LocalizedStringKey

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: "\(number)")
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.accentColor))
            Text(title).font(.headline)
        }
    }
}

private struct ColorControls: View {
    @ObservedObject var screen: ScreenController
    @Binding var channel: ColorChannel

    private func binding(_ keyPath: WritableKeyPath<ChannelAdjustment, Double>) -> Binding<Double> {
        Binding(
            get: { screen.colorAdjustments[channel][keyPath: keyPath] },
            set: { value in
                var all = screen.colorAdjustments
                all[channel][keyPath: keyPath] = value
                screen.setColorAdjustments(all)
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(number: 2, title: "Adjust colors")
                Picker("Color channel", selection: $channel) {
                    Text("All channels").tag(ColorChannel.all)
                    Text("Red").tag(ColorChannel.red)
                    Text("Green").tag(ColorChannel.green)
                    Text("Blue").tag(ColorChannel.blue)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                VStack(spacing: 14) {
                    AdjustSlider(title: "Brightness", symbol: "sun.max.fill", tint: tint,
                                 value: binding(\.brightness), range: -1...1, neutral: 0,
                                 format: { String(format: "%+.0f", $0 * 100) })
                    AdjustSlider(title: "Contrast", symbol: "circle.lefthalf.filled", tint: tint,
                                 value: binding(\.contrast), range: -1...1, neutral: 0,
                                 format: { String(format: "%+.0f", $0 * 100) })
                    AdjustSlider(title: "Gamma", symbol: "slider.horizontal.below.rectangle", tint: tint,
                                 value: binding(\.gamma), range: ChannelAdjustment.gammaRange, neutral: 1,
                                 format: { String(format: "%.2f", $0) })
                }
                .padding(14)
                .glassCard(cornerRadius: 14)

                VStack(spacing: 14) {
                    AdjustSlider(title: "Saturation", symbol: "drop.fill", tint: .pink,
                                 value: Binding(
                                    get: { screen.colorAdjustments.saturation },
                                    set: { value in
                                        var all = screen.colorAdjustments
                                        all.saturation = value
                                        screen.setColorAdjustments(all)
                                    }),
                                 range: 0...1, neutral: VibranceProfile.neutral,
                                 format: { String(format: "%.0f%%", $0 * 100) })
                    AdjustSlider(title: "Vibrance", symbol: "sparkles", tint: .purple,
                                 value: Binding(
                                    get: { screen.colorAdjustments.vibrance },
                                    set: { value in
                                        var all = screen.colorAdjustments
                                        all.vibrance = value
                                        screen.setColorAdjustments(all)
                                    }),
                                 range: 0...1, neutral: VibranceProfile.neutral,
                                 format: { String(format: "%.0f%%", $0 * 100) })
                }
                .padding(14)
                .glassCard(cornerRadius: 14)

                if !screen.supportsLUTProfiles {
                    Label("On this display Vibrance works like a gentler Saturation: macOS mishandles the advanced profile it needs on built-in and HDR panels.", systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if case .failed(let reason) = screen.vibranceStatus {
                    Label(reason, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if screen.vibranceStatus == .active {
                    Label("Color profile active", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Button {
                        var all = screen.colorAdjustments
                        all[channel] = ChannelAdjustment()
                        screen.setColorAdjustments(all)
                    } label: {
                        Label("Reset this channel", systemImage: "arrow.uturn.backward")
                    }
                    .disabled(screen.colorAdjustments[channel].isIdentity)
                    Spacer()
                    Button {
                        screen.setColorAdjustments(ColorAdjustments())
                    } label: {
                        Label("Reset all", systemImage: "arrow.counterclockwise")
                    }
                    .disabled(screen.colorAdjustments.isIdentity)
                }
                .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(number: 3, title: "Preview")
                TestPattern()
                    .frame(height: 96)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                Text("Changes apply instantly and are remembered for this display, even after you unplug and reconnect it. The preview is drawn through your adjustments, like everything else on the screen.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var tint: Color {
        switch channel {
        case .all: return .accentColor
        case .red: return .red
        case .green: return .green
        case .blue: return .blue
        }
    }
}

private struct AdjustSlider: View {
    let title: LocalizedStringKey
    let symbol: String
    let tint: Color
    @Binding var value: Double
    let range: ClosedRange<Double>
    let neutral: Double
    let format: (Double) -> String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .frame(width: 20)
                .accessibilityHidden(true)
            Text(title)
                .frame(width: 104, alignment: .leading)
            Slider(value: $value, in: range)
                .tint(tint)
                .accessibilityLabel(Text(title))
            Text(verbatim: format(value))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 42, alignment: .trailing)
            Button {
                value = neutral
            } label: {
                Image(systemName: "arrow.uturn.backward.circle")
            }
            .buttonStyle(.borderless)
            .disabled(abs(value - neutral) < 0.0005)
            .help(Text("Reset"))
            .accessibilityLabel(Text("Reset"))
        }
    }
}

/// Grey ramp + color bars + skin-ish patches: enough to judge a change by eye.
private struct TestPattern: View {
    private let bars: [Color] = [
        Color(white: 0.8), .yellow, .cyan, .green, .pink, .red, .blue,
    ]

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(0..<bars.count, id: \.self) { i in bars[i] }
            }
            .frame(maxHeight: .infinity)
            LinearGradient(colors: [.black, .white], startPoint: .leading, endPoint: .trailing)
                .frame(height: 22)
            HStack(spacing: 0) {
                ForEach(0..<16, id: \.self) { i in
                    Color(white: Double(i) / 15)
                }
            }
            .frame(height: 22)
        }
    }
}
