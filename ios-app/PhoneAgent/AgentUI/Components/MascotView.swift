import SwiftUI

public enum MascotState: String, CaseIterable, Identifiable, Sendable {
    case idle, listening, thinking, acting, confirming, succeeded, error, standby

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .idle: String(localized: "Idle")
        case .listening: String(localized: "Listening")
        case .thinking: String(localized: "Thinking")
        case .acting: String(localized: "Acting")
        case .confirming: String(localized: "Confirming")
        case .succeeded: String(localized: "Succeeded")
        case .error: String(localized: "Error")
        case .standby: String(localized: "Standby")
        }
    }
}

public struct MascotStyle: Sendable {
    public var outerBezel: Color
    public var innerBezel: Color
    public var screen: Color
    public var primaryEye: Color
    public var errorEye: Color
    public var crtEnabled: Bool
    public var crtStrength: Float

    public init(
        outerBezel: Color = Color(red: 0.85, green: 0.84, blue: 0.82),
        innerBezel: Color = Color(red: 0.14, green: 0.145, blue: 0.155),
        screen: Color = Color(red: 0.075, green: 0.08, blue: 0.09),
        primaryEye: Color = Color(red: 0.96, green: 0.62, blue: 0.17),
        errorEye: Color = Color(red: 0.98, green: 0.36, blue: 0.22),
        crtEnabled: Bool = true,
        crtStrength: Float = 0.34
    ) {
        self.outerBezel = outerBezel
        self.innerBezel = innerBezel
        self.screen = screen
        self.primaryEye = primaryEye
        self.errorEye = errorEye
        self.crtEnabled = crtEnabled
        self.crtStrength = crtStrength
    }

    public static let `default` = MascotStyle()
}

public struct MascotView: View {
    public var state: MascotState
    /// Normalized microphone level for the listening expression.
    public var audioLevel: CGFloat
    public var size: CGFloat
    public var style: MascotStyle

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(state: MascotState, audioLevel: CGFloat = 0.35, size: CGFloat = 180, style: MascotStyle = .default) {
        self.state = state
        self.audioLevel = audioLevel
        self.size = size
        self.style = style
    }

    public var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.30).fill(style.outerBezel)
            RoundedRectangle(cornerRadius: size * 0.26).fill(style.innerBezel)
                .padding(size * 0.045)
            RoundedRectangle(cornerRadius: size * 0.20).fill(style.screen)
                .padding(.horizontal, size * 0.11)
                .padding(.top, size * 0.11)
                .padding(.bottom, size * 0.19)

            ZStack {
                MascotEyes(
                    state: state, audioLevel: audioLevel,
                    color: state == .error ? style.errorEye : style.primaryEye,
                    reduceMotion: reduceMotion
                )
                .id(state)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.88, anchor: Self.eyeCenter)))
            }
            // A cubic with linear x and horizontal end tangents gives smoothstep.
            .animation(.timingCurve(1.0 / 3, 0, 2.0 / 3, 1, duration: 0.26), value: state)
            .layerEffect(
                ShaderLibrary.mascotCRTScanlines(.float(max(2, Float(size) * 0.018)), .float(style.crtStrength)),
                maxSampleOffset: .zero,
                isEnabled: style.crtEnabled && size >= 44
            )
        }
        .frame(width: size, height: size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Assistant mascot")
        .accessibilityValue(Text(state.displayName))
        .accessibilityAddTraits(.isImage)
    }

    fileprivate static let eyeCenter = UnitPoint(x: 0.5, y: 0.455)
}

private struct MascotEyes: View {
    let state: MascotState
    let audioLevel: CGFloat
    let color: Color
    let reduceMotion: Bool

    // The state-specific view identity gives each expression its own entry time,
    // including an outgoing expression while SwiftUI finishes its transition.
    @State private var enteredAt = Date.now

    var body: some View {
        TimelineView(.animation(paused: state == .standby || reduceMotion)) { timeline in
            let time = reduceMotion ? 0 : max(0, timeline.date.timeIntervalSince(enteredAt))
            Canvas { context, size in
                var glow = context
                glow.addFilter(.blur(radius: size.width * 0.045))
                let scale = size.width / 100

                for isLeft in [true, false] {
                    let eye = eyeShape(isLeft: isLeft, time: time)
                    let placement = CGAffineTransform(
                        a: scale, b: 0, c: 0, d: scale,
                        tx: size.width * (isLeft ? 0.365 : 0.635),
                        ty: size.height * MascotView.eyeCenter.y
                    )
                    let path = eye.path.applying(placement)
                    glow.fill(path, with: .color(color.opacity(eye.glow)))
                    context.fill(path, with: .color(color.opacity(eye.brightness)))
                }
            }
        }
    }

    // Paths are centered on a single eye, in units of one percent of the chassis width.
    private func eyeShape(isLeft: Bool, time: TimeInterval) -> (path: Path, brightness: Double, glow: Double) {
        func rect(_ width: CGFloat, _ height: CGFloat, x: CGFloat = 0, y: CGFloat = 0) -> CGRect {
            CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height)
        }

        switch state {
        case .idle:
            let phase = time.truncatingRemainder(dividingBy: 4.3)
            let openness = phase < 4.14 ? 1 : max(0.12, abs(cos((phase - 4.14) / 0.16 * .pi)))
            let height = 16.5 * openness
            let path = Path(roundedRect: rect(16.5, height), cornerRadius: height * 0.26, style: .continuous)
            return (path, 0.95, 0.65 * (0.86 + 0.14 * sin(time * 2)))

        case .listening:
            let input = min(max(audioLevel, 0), 1)
            let quietPulse = 0.175 * (1 + sin(time * 5))
            let level = input + (1 - input) * quietPulse
            let diameter = 13.6 * (0.90 + 0.24 * level)
            let ring = Path(ellipseIn: rect(diameter, diameter)).strokedPath(.init(lineWidth: 3))
            return (ring, 1, 0.78)

        case .thinking:
            let x = 5.5 * sin(time * 2.2)
            let brightness = 0.88 + 0.12 * sin(time * 4.2 + (isLeft ? 0 : .pi))
            return (Path(ellipseIn: rect(18, 18, x: x)), brightness, 0.62 * brightness)

        case .acting:
            let wave = max(0, sin(time * 5.6 - (isLeft ? 0 : 1.05)))
            let x = 2.4 * wave
            var chevron = Path()
            chevron.move(to: CGPoint(x: x - 3.8, y: -6.2))
            chevron.addLine(to: CGPoint(x: x + 3.8, y: 0))
            chevron.addLine(to: CGPoint(x: x - 3.8, y: 6.2))
            let path = chevron.strokedPath(.init(lineWidth: 3.6, lineCap: .round, lineJoin: .round))
            let brightness = 0.52 + 0.48 * wave
            return (path, brightness, 0.72 * brightness)

        case .confirming:
            let phase = time.truncatingRemainder(dividingBy: 2)
            let pulse = phase < 0.7 ? pow(sin(.pi * phase / 0.35), 2) : 0
            let side = (isLeft ? 17.5 : 13.5) * (1 + 0.06 * pulse)
            let path = Path(roundedRect: rect(side, side), cornerRadius: side * 0.28, style: .continuous)
            return (path, 0.84 + 0.16 * pulse, 0.55 + 0.35 * pulse)

        case .succeeded:
            let bounce = -3.2 * sin(.pi * min(time / 0.45, 1))
            let y = 2.4 + bounce + 1.4 * sin(time * 4)
            var arc = Path()
            arc.addArc(center: CGPoint(x: 0, y: y), radius: 6.8,
                       startAngle: .degrees(205), endAngle: .degrees(335), clockwise: false)
            return (arc.strokedPath(.init(lineWidth: 3.4, lineCap: .round)), 1, 0.78)

        case .error:
            let shake = 2.8 * sin(time * 42) * exp(-time * 6.5)
            let brightness = 0.79 + 0.21 * sin(time * 4.2)
            let path = Path(roundedRect: rect(14.5, 3.4, x: shake), cornerRadius: 1.7)
            return (path, brightness, 0.72 * brightness)

        case .standby:
            return (Path(roundedRect: rect(13.5, 2.6), cornerRadius: 1.3), 0.55, 0.28)
        }
    }
}

#if DEBUG
#Preview("Interactive Playground") {
    MascotInteractivePreview()
}

#Preview("All States Grid") {
    ScrollView {
        LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], spacing: 20) {
            ForEach(MascotState.allCases) { state in
                VStack(spacing: 8) {
                    MascotView(state: state, audioLevel: 0.65, size: 120)
                        .accessibilityHidden(true)
                    Text(state.displayName).font(.subheadline.weight(.medium))
                }
            }
        }
        .padding()
    }
    .background(Color(red: 0.97, green: 0.96, blue: 0.94))
    .preferredColorScheme(.light)
}

#Preview("Sizes & Dark Surface") {
    VStack(spacing: 32) {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .bottom, spacing: 8) { MascotSizeSamples() }
            LazyVGrid(columns: [.init(.flexible()), .init(.flexible())], spacing: 16) { MascotSizeSamples() }
        }
        HStack(spacing: 12) {
            ForEach([MascotState.acting, .listening, .thinking, .error]) { state in
                MascotView(state: state, audioLevel: 0.75, size: 64)
            }
        }
    }
    .padding()
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color(red: 0.09, green: 0.095, blue: 0.11))
    .preferredColorScheme(.dark)
}

private struct MascotSizeSamples: View {
    var body: some View {
        ForEach([32, 56, 96, 140], id: \.self) { size in
            VStack(spacing: 8) {
                MascotView(state: .idle, size: CGFloat(size))
                Text("\(size) pt").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }
}

private struct MascotInteractivePreview: View {
    @State private var state: MascotState = .idle
    @State private var audioLevel: CGFloat = 0.55
    @State private var size: CGFloat = 200
    @State private var crtEnabled = true
    @State private var darkBackground = false

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                MascotView(state: state, audioLevel: audioLevel, size: size, style: MascotStyle(crtEnabled: crtEnabled))
                    .frame(height: 226)

                LazyVGrid(columns: [.init(.adaptive(minimum: 84))], spacing: 8) {
                    ForEach(MascotState.allCases) { item in
                        Button {
                            state = item
                        } label: {
                            Text(item.displayName)
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .foregroundStyle(state == item ? .black : Color.primary)
                                .background(state == item ? MascotStyle.default.primaryEye : Color.primary.opacity(0.08),
                                            in: .rect(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(state == item ? .isSelected : [])
                    }
                }

                if state == .listening {
                    LabeledContent("Audio") {
                        Slider(value: $audioLevel, in: 0...1) { Text("Audio") }
                            .labelsHidden()
                    }
                }
                LabeledContent("Size") {
                    Slider(value: $size, in: 32...220) { Text("Size") }
                        .labelsHidden()
                    Text("\(Int(size)) pt").monospacedDigit().fixedSize()
                }
                Toggle("CRT scanlines", isOn: $crtEnabled)
                Toggle("Dark background", isOn: $darkBackground)
            }
            .padding(20)
        }
        .background(darkBackground ? Color(red: 0.09, green: 0.095, blue: 0.11) : Color(red: 0.97, green: 0.96, blue: 0.94))
        .preferredColorScheme(darkBackground ? .dark : .light)
    }
}
#endif
