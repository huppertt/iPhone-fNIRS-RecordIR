import SwiftUI

enum BrainSummaryMeasurement: String, CaseIterable, Identifiable {
    case flow, tissueOxygen, eeg

    var id: String { rawValue }
    static func forDevice(_ device: CaptureDevice) -> [BrainSummaryMeasurement] {
        allCases.filter { $0 != .eeg || device.includesEEG }
    }
    var title: String {
        switch self {
        case .flow: "Cerebral Blood Flow"
        case .tissueOxygen: "Brain Tissue Oxygenation"
        case .eeg: "EEG Alpha / Beta Ratio"
        }
    }
    var shortTitle: String {
        switch self {
        case .flow: "Blood Flow"
        case .tissueOxygen: "Tissue Oxygen"
        case .eeg: "EEG"
        }
    }
    var color: Color {
        switch self {
        case .flow: .purple
        case .tissueOxygen: .cyan
        case .eeg: .teal
        }
    }
    var suffix: String {
        switch self {
        case .flow: "a.u."
        case .tissueOxygen: "%"
        case .eeg: "ratio"
        }
    }
    func value(in metrics: SessionSummaryMetrics?) -> Double? {
        switch self {
        case .flow: metrics?.cerebralBloodFlowAU
        case .tissueOxygen: metrics?.tissueOxygenSaturationPercent
        case .eeg: metrics?.alphaBetaRatio
        }
    }
    func level(for value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0 else { return nil }
        switch self {
        case .tissueOxygen: return min(1, value / 100)
        case .flow:
            let displayValue = max(0, SessionSummaryMetrics.flowOnOriginalMuseDisplayScale(value))
            return displayValue / (displayValue + 1)
        case .eeg: return value / (value + 1)
        }
    }
    func formatted(_ value: Double?) -> String {
        BrainValueFormatting.string(value, suffix: suffix, decimals: self == .eeg ? 2 : 1)
    }
}

enum BrainValueFormatting {
    static func string(_ value: Double?, suffix: String, decimals: Int = 1) -> String {
        guard let value, value.isFinite else { return "—" }
        // Preserve meaningful nonzero values when fixed precision would round to zero.
        let number = value != 0 && abs(value) < pow(10, -Double(decimals)) / 2
            ? String(format: "%.2g", value)
            : String(format: "%.*f", decimals, value)
        return "\(number) \(suffix)"
    }
}

struct FrontalBrainImage: View {
    let leftLevel: Double?
    let rightLevel: Double?

    var body: some View {
        GeometryReader { geometry in
            let size = min(geometry.size.width, geometry.size.height)
            ZStack {
                Image("LiveFrontalBrain").resizable().scaledToFit()
                ZStack {
                    patch(level: leftLevel, size: size).position(x: size * 0.31, y: size * 0.39)
                    patch(level: rightLevel, size: size).position(x: size * 0.69, y: size * 0.39)
                }
                .mask(Image("LiveFrontalBrain").resizable().scaledToFit())
            }
            .frame(width: size, height: size)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func patch(level: Double?, size: CGFloat) -> some View {
        RadialGradient(
            stops: [
                .init(color: .red.opacity(0.95), location: 0),
                .init(color: .orange.opacity(0.9), location: 0.22),
                .init(color: .yellow.opacity(0.8), location: 0.42),
                .init(color: .green.opacity(0.6), location: 0.62),
                .init(color: .clear, location: 1),
            ], center: .center, startRadius: 0, endRadius: size * 0.28
        )
        .frame(width: size * 0.56, height: size * 0.63)
        .scaleEffect(0.7 + 0.45 * (level ?? 0))
        .opacity(level.map { 0.12 + 0.88 * sqrt(min(1, max(0, $0))) } ?? 0)
    }
}

struct BrainValueObservation: Identifiable {
    let id: UUID
    let date: Date
    let value: Double?
    var unavailableMessage: String? = nil
}

enum RecordingStripVisualization {
    case brain
    case heart
}

struct SystemicHeartImage: View {
    let level: Double?

    private var intensity: Double {
        guard let level, level.isFinite else { return 0 }
        return min(1, max(0, level))
    }

    var body: some View {
        let brightness = 0.16 + 0.84 * sqrt(intensity)
        ZStack {
            Image(systemName: "heart.fill")
                .resizable()
                .scaledToFit()
                .foregroundStyle(
                    LinearGradient(
                        colors: [.green, .yellow, .orange, .red],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .blur(radius: 9)
                .opacity(brightness * 0.75)
                .scaleEffect(1.12)
            Image(systemName: "heart.fill")
                .resizable()
                .scaledToFit()
                .foregroundStyle(
                    LinearGradient(
                        colors: [.green, .yellow, .orange, .red],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .opacity(brightness)
                .brightness((intensity - 0.5) * 0.22)
        }
        .accessibilityHidden(true)
    }
}

struct UnavailableEEGView: View {
    let message: String

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(AppPalette.warning)
            Text(message).font(.caption).multilineTextAlignment(.center)
            Text("This does not mean no brain activity.")
                .font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

struct BrainRecordingStrip: View {
    let observations: [BrainValueObservation]
    let title: String
    let color: Color
    let brainHeight: CGFloat
    var visualization: RecordingStripVisualization = .brain
    var selectedID: UUID?
    let level: (Double?) -> Double?
    let formatted: (Double?) -> String
    var select: ((UUID) -> Void)?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(observations) { observation in
                        Group {
                            if let select {
                                Button { select(observation.id) } label: { card(observation) }
                                    .buttonStyle(.plain)
                            } else {
                                card(observation)
                            }
                        }
                        .id(observation.id)
                    }
                }
                .padding(.vertical, 3)
            }
            .onAppear { if let selectedID { proxy.scrollTo(selectedID, anchor: .center) } }
            .onChange(of: selectedID) { _, id in
                if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } }
            }
        }
        .accessibilityLabel("\(title) for each recording")
    }

    private func card(_ observation: BrainValueObservation) -> some View {
        let intensity = level(observation.value)
        return VStack(spacing: 5) {
            if let message = observation.unavailableMessage {
                UnavailableEEGView(message: message).frame(width: max(110, brainHeight))
            } else {
                Group {
                    switch visualization {
                    case .brain:
                        FrontalBrainImage(leftLevel: intensity, rightLevel: intensity)
                    case .heart:
                        SystemicHeartImage(level: intensity)
                    }
                }
                .frame(width: brainHeight, height: brainHeight)
                Text(formatted(observation.value)).font(.caption.weight(.semibold)).foregroundStyle(color)
            }
            Text(observation.date.formatted(date: .omitted, time: .standard))
                .font(.caption2).foregroundStyle(.secondary)
            if selectedID != nil {
                Label(selectedID == observation.id ? "Current" : " ", systemImage: "checkmark.circle.fill")
                    .font(.caption2).foregroundStyle(.cyan)
                    .opacity(selectedID == observation.id ? 1 : 0)
            }
        }
        .padding(8)
        .background(color.opacity(selectedID == observation.id ? 0.2 : 0.08), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(selectedID == observation.id ? .cyan : color.opacity(0.35)))
    }
}
