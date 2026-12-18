import SwiftData
import SwiftUI
import UIKit
import CoreGraphics
import MendiSereniBrainKit

struct QuickSessionScreen: View {
    let profileID: UUID
    let participantSessionID: UUID
    let profileName: String
    let device: CaptureDevice
    let qualityPassed: Bool
    let qualityWarning: String
    let onComplete: (UUID) -> Void

    @Environment(\.modelContext) private var modelContext
    @StateObject private var controller = QuickSessionController()
    @State private var showingEarlyStopConfirmation = false

    private var assemblyProgress: Double {
        1 - Double(controller.secondsRemaining) / Double(QuickSessionController.duration)
    }

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            VStack(spacing: 20) {
                Text("Your session is running")
                    .font(.title.bold())
                DeviceBatteryStatusView(device: device)
                Text("Settle in and keep still as the magnifying glass reveals the brain.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: 340)

                BrainAssemblyView(
                    progress: assemblyProgress,
                    startedAt: controller.startedAt ?? .now
                )
                    .frame(maxHeight: 340)
                    .accessibilityLabel("A magnifying glass reveals color blocks in the brain during recording")

                Text(timeRemainingText)
                    .font(.system(size: 31, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 9)
                    .background(AppPalette.card, in: Capsule())
                    .accessibilityLabel("\(controller.secondsRemaining) seconds remaining")

                Label("Recording \(device.subtitle) data", systemImage: "waveform.path")
                    .font(.headline)
                    .foregroundStyle(AppPalette.cyan)
                Text("No live brain measurements are shown during this session.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if !qualityPassed {
                    Label("Continuing with a signal-quality warning.", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(AppPalette.warning)
                        .multilineTextAlignment(.center)
                }

                if let errorMessage = controller.errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }

                if controller.isRunning {
                    Button("End session early") {
                        showingEarlyStopConfirmation = true
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                } else if controller.errorMessage == nil {
                    ProgressView("Preparing recording…")
                        .tint(AppPalette.cyan)
                }
                Spacer(minLength: 0)
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("Quick session")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            controller.start(
                device: device,
                profileID: profileID,
                participantSessionID: participantSessionID,
                profileName: profileName,
                qualityPassed: qualityPassed,
                qualityWarning: qualityWarning,
                modelContext: modelContext
            )
            UIApplication.shared.isIdleTimerDisabled = controller.isRunning
        }
        .onChange(of: controller.isRunning) { _, isRunning in
            UIApplication.shared.isIdleTimerDisabled = isRunning
        }
        .onChange(of: controller.savedSessionID) { _, sessionID in
            if let sessionID { onComplete(sessionID) }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            controller.stopIfNeeded()
        }
        .confirmationDialog(
            "End this recording early?",
            isPresented: $showingEarlyStopConfirmation,
            titleVisibility: .visible
        ) {
            Button("End and save recording", role: .destructive) {
                controller.stopEarly()
            }
            Button("Keep recording", role: .cancel) {}
        } message: {
            Text("The data collected so far will be saved as a partial session.")
        }
    }

    private var timeRemainingText: String {
        let minutes = controller.secondsRemaining / 60
        let seconds = controller.secondsRemaining % 60
        return String(format: "%02d:%02d remaining", minutes, seconds)
    }
}

private struct BrainAssemblyView: View {
    let progress: Double
    let startedAt: Date

    private let columns = 5
    private let rows = 3
    @State private var revealOrder = Array(0..<15).shuffled()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: false)) { timeline in
            GeometryReader { geometry in
                let animatedProgress = min(
                    1,
                    max(0,                     timeline.date.timeIntervalSince(startedAt) /
                        Double(QuickSessionController.duration - 5))
                )
                let count = columns * rows
                let filledCount = min(count, Int(animatedProgress * Double(count)))
                let revealedCells = Set(revealOrder.prefix(filledCount))
                let cellWidth = geometry.size.width / CGFloat(columns)
                let cellHeight = geometry.size.height / CGFloat(rows)
                let colors = demoPuzzleColors

                ZStack {
                    Color.black
                    Image("BrainUnderLay")
                        .resizable()
                        .scaledToFit()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .opacity(0.13)

                    AngularGradient(
                        colors: colors,
                        center: .center,
                        startAngle: .degrees(-90),
                        endAngle: .degrees(270)
                    )
                    .mask {
                        Image("BrainUnderLay")
                            .resizable()
                            .scaledToFit()
                            .frame(width: geometry.size.width, height: geometry.size.height)
                    }
                    .mask {
                        Canvas { context, size in
                            for index in revealedCells {
                                let row = index / columns
                                let column = index % columns
                                let rect = CGRect(
                                    x: CGFloat(column) * cellWidth + 1,
                                    y: CGFloat(row) * cellHeight + 1,
                                    width: cellWidth - 2,
                                    height: cellHeight - 2
                                )
                                context.fill(
                                    Path(roundedRect: rect, cornerRadius: 8),
                                    with: .color(.white)
                                )

                                let tabRadius = min(cellWidth, cellHeight) * 0.13
                                if column < columns - 1, index.isMultiple(of: 2) {
                                    let tab = CGRect(
                                        x: rect.maxX - tabRadius * 0.15,
                                        y: rect.midY - tabRadius,
                                        width: tabRadius * 2,
                                        height: tabRadius * 2
                                    )
                                    context.fill(Path(ellipseIn: tab), with: .color(.white))
                                }
                                if row < rows - 1, index.isMultiple(of: 3) {
                                    let tab = CGRect(
                                        x: rect.midX - tabRadius,
                                        y: rect.maxY - tabRadius * 0.15,
                                        width: tabRadius * 2,
                                        height: tabRadius * 2
                                    )
                                    context.fill(Path(ellipseIn: tab), with: .color(.white))
                                }
                            }
                        }
                    }
                    .overlay {
                        Image("BrainUnderLay")
                            .resizable()
                            .scaledToFit()
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .blendMode(.screen)
                            .opacity(animatedProgress > 0 ? 0.32 : 0)
                            .mask {
                                Canvas { context, size in
                                    for index in revealedCells {
                                        let row = index / columns
                                        let column = index % columns
                                        let rect = CGRect(
                                            x: CGFloat(column) * cellWidth + 1,
                                            y: CGFloat(row) * cellHeight + 1,
                                            width: cellWidth - 2,
                                            height: cellHeight - 2
                                        )
                                        context.fill(Path(roundedRect: rect, cornerRadius: 8), with: .color(.white))
                                    }
                                }
                            }
                    }

                    magnifyingGlass(
                        in: geometry.size,
                        now: timeline.date,
                        count: count,
                        progress: animatedProgress,
                        cellWidth: cellWidth,
                        cellHeight: cellHeight
                    )

                    RoundedRectangle(cornerRadius: 20)
                        .stroke(AppPalette.cyan.opacity(0.16), lineWidth: 1)
                }
                .clipShape(RoundedRectangle(cornerRadius: 20))
            }
        }
        .aspectRatio(1.22, contentMode: .fit)
    }

    private var demoPuzzleColors: [Color] {
        [
            Color(red: 0.12, green: 0.52, blue: 1.0),
            Color(red: 0.49, green: 0.25, blue: 1.0),
            Color(red: 1.0, green: 0.2, blue: 0.58),
            Color(red: 1.0, green: 0.39, blue: 0.16),
            Color(red: 1.0, green: 0.78, blue: 0.12),
            Color(red: 0.22, green: 0.95, blue: 0.48),
            Color(red: 0.08, green: 0.82, blue: 1.0),
        ]
    }

    private func magnifyingGlass(
        in size: CGSize,
        now: Date,
        count: Int,
        progress: Double,
        cellWidth: CGFloat,
        cellHeight: CGFloat
    ) -> some View {
        let positionInOrder = min(Double(count - 1), progress * Double(count))
        let orderIndex = Int(positionInOrder)
        let nextOrderIndex = min(count - 1, orderIndex + 1)
        let interpolation = positionInOrder - Double(orderIndex)
        let cellIndex = revealOrder[orderIndex]
        let nextCellIndex = revealOrder[nextOrderIndex]
        let row = cellIndex / columns
        let column = cellIndex % columns
        let nextRow = nextCellIndex / columns
        let nextColumn = nextCellIndex % columns
        let elapsed = now.timeIntervalSinceReferenceDate
        let phase = elapsed * 0.7
        let targetX = CGFloat(column) * cellWidth + (CGFloat(nextColumn - column) * cellWidth * interpolation)
        let targetY = CGFloat(row) * cellHeight + (CGFloat(nextRow - row) * cellHeight * interpolation)
        let center = CGPoint(
            x: targetX + cellWidth / 2 + sin(phase) * cellWidth * 0.1,
            y: targetY + cellHeight / 2 + cos(phase * 0.83) * cellHeight * 0.1
        )

        return ZStack {
            Circle()
                .fill(.white.opacity(0.12))
                .overlay(Circle().stroke(.white.opacity(0.9), lineWidth: 3))
                .frame(width: 56, height: 56)
                .overlay {
                    Circle()
                        .stroke(AppPalette.cyan.opacity(0.7), lineWidth: 1)
                        .padding(7)
                }
                .shadow(color: AppPalette.cyan.opacity(0.55), radius: 10)
            Capsule()
                .fill(
                    LinearGradient(
                        colors: [.white, AppPalette.cyan],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: 12, height: 32)
                .overlay(Capsule().stroke(.white.opacity(0.8), lineWidth: 1))
                .rotationEffect(.degrees(-43))
                .offset(x: 23, y: 25)
        }
        .position(center)
    }
}

struct SummaryBrainMetrics {
    let tissueOxygenLevel: Double
    let bloodFlowLevel: Double
    let eegPowerLevel: Double

    init(
        _ metrics: SessionSummaryMetrics?,
        baseline: SessionSummaryMetrics? = nil,
        emphasizeLiveChanges: Bool = false
    ) {
        let reference = baseline ?? metrics
        tissueOxygenLevel = Self.level(
            difference: Self.difference(
                metrics?.tissueOxygenSaturationPercent,
                reference?.tissueOxygenSaturationPercent
            ),
            scale: emphasizeLiveChanges ? 1.5 : 5.0,
            centered: emphasizeLiveChanges
        )
        bloodFlowLevel = Self.level(
            difference: Self.difference(metrics?.cerebralBloodFlowAU, reference?.cerebralBloodFlowAU),
            scale: emphasizeLiveChanges ? 0.5 : 2.0,
            centered: emphasizeLiveChanges
        )

        let eegDifferences = [
            Self.difference(metrics?.alphaToDeltaRatio, reference?.alphaToDeltaRatio),
            Self.difference(metrics?.betaToDeltaRatio, reference?.betaToDeltaRatio)
        ].compactMap { $0 }
        let meanEEGDifference = eegDifferences.isEmpty
            ? nil
            : eegDifferences.reduce(0, +) / Double(eegDifferences.count)
        eegPowerLevel = Self.level(
            difference: meanEEGDifference,
            scale: emphasizeLiveChanges ? 0.015 : 0.025,
            centered: emphasizeLiveChanges
        )
    }

    private static func difference(_ value: Double?, _ reference: Double?) -> Double? {
        guard let value, let reference, value.isFinite, reference.isFinite else { return nil }
        return value - reference
    }

    private static func level(difference: Double?, scale: Double, centered: Bool) -> Double {
        guard let difference else { return 0.06 }
        if centered {
            let normalized = min(1, max(-1, difference / scale))
            return 0.5 + 0.44 * normalized
        }
        let normalized = min(1, max(0, difference / scale))
        return 0.06 + (0.92 - 0.06) * pow(normalized, 0.65)
    }
}

struct ColorfulBrainIllustration: View {
    let metrics: SummaryBrainMetrics

    var body: some View {
        ZStack {
            Image("BrainUnderLay")
                .resizable()
                .scaledToFit()
                .opacity(0.82)
            Image(decorative: BrainActivityRenderer.image(for: metrics), scale: 1)
                .resizable()
                .scaledToFit()
        }
        .accessibilityLabel("Brain color intensity reflects tissue oxygen saturation, cerebral blood flow, and alpha and beta EEG power relative to baseline")
    }
}

@MainActor
private enum BrainActivityRenderer {
    private static let width = 360
    private static let height = 288
    private static let spatialWaves: [(Double, Double, Double)] = [
        (1.7, 0.9, 0.2),
        (0.8, -2.1, 1.4),
        (2.4, 1.9, 2.7),
        (3.1, -0.7, 4.1),
        (1.4, -2.8, 5.2)
    ]
    private static let palette: [[Double]] = [
        [1.0, 48.0 / 255, 48.0 / 255],
        [160.0 / 255, 32.0 / 255, 240.0 / 255],
        [22.0 / 255, 139.0 / 255, 1.0],
        [34.0 / 255, 211.0 / 255, 91.0 / 255],
        [1.0, 226.0 / 255, 43.0 / 255]
    ]
    private static let pattern = makePattern()

    private struct Pattern {
        let weights: [Float]
        let activityAlpha: [Float]
    }

    static func image(for metrics: SummaryBrainMetrics) -> CGImage {
        let intensityLevels = [
            metrics.tissueOxygenLevel,
            metrics.eegPowerLevel,
            metrics.tissueOxygenLevel,
            metrics.bloodFlowLevel,
            metrics.eegPowerLevel
        ]
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for pixelIndex in 0..<(width * height) {
            let weightOffset = pixelIndex * spatialWaves.count
            var red = 0.0
            var green = 0.0
            var blue = 0.0
            var intensity = 0.0
            for colorIndex in spatialWaves.indices {
                let weight = Double(pattern.weights[weightOffset + colorIndex])
                red += weight * palette[colorIndex][0]
                green += weight * palette[colorIndex][1]
                blue += weight * palette[colorIndex][2]
                intensity += weight * intensityLevels[colorIndex]
            }

            let alpha = min(1, max(0, Double(pattern.activityAlpha[pixelIndex]) * intensity * 0.90))
            let pixelOffset = pixelIndex * 4
            pixels[pixelOffset] = UInt8((red * alpha * 255).rounded())
            pixels[pixelOffset + 1] = UInt8((green * alpha * 255).rounded())
            pixels[pixelOffset + 2] = UInt8((blue * alpha * 255).rounded())
            pixels[pixelOffset + 3] = UInt8((alpha * 255).rounded())
        }

        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
                    .union(.byteOrder32Big),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              )
        else {
            preconditionFailure("Could not build the colored brain activity image.")
        }
        return image
    }

    private static func makePattern() -> Pattern {
        guard let activityImage = UIImage(named: "BrainActivityGlobal")?.cgImage else {
            preconditionFailure("BrainActivityGlobal asset is missing.")
        }

        var sourcePixels = [UInt8](repeating: 0, count: width * height * 4)
        sourcePixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
                    .union(.byteOrder32Big).rawValue
            ) else {
                preconditionFailure("Could not prepare the brain activity mask.")
            }
            context.clear(CGRect(x: 0, y: 0, width: width, height: height))
            let scale = min(
                CGFloat(width) / CGFloat(activityImage.width),
                CGFloat(height) / CGFloat(activityImage.height)
            )
            let imageSize = CGSize(
                width: CGFloat(activityImage.width) * scale,
                height: CGFloat(activityImage.height) * scale
            )
            let imageRect = CGRect(
                x: (CGFloat(width) - imageSize.width) / 2,
                y: (CGFloat(height) - imageSize.height) / 2,
                width: imageSize.width,
                height: imageSize.height
            )
            context.draw(activityImage, in: imageRect)
        }

        var weights = [Float](repeating: 0, count: width * height * spatialWaves.count)
        var activityAlpha = [Float](repeating: 0, count: width * height)
        for yIndex in 0..<height {
            let y = Double(yIndex) / Double(height - 1)
            for xIndex in 0..<width {
                let pixelIndex = yIndex * width + xIndex
                let byteOffset = pixelIndex * 4
                let luminance = Double(max(
                    sourcePixels[byteOffset],
                    max(sourcePixels[byteOffset + 1], sourcePixels[byteOffset + 2])
                )) / 255
                let sourceAlpha = Double(sourcePixels[byteOffset + 3]) / 255
                let mask = pow(min(1, max(0, (luminance - 0.015) / 0.65)), 0.7)
                    * sourceAlpha * 0.82
                activityAlpha[pixelIndex] = Float(mask)

                let x = Double(xIndex) / Double(width - 1)
                var scores = spatialWaves.map { frequencyX, frequencyY, phase in
                    sin(2 * Double.pi * (frequencyX * x + frequencyY * y) + phase)
                }
                let maximumScore = scores.max() ?? 0
                var totalWeight = 0.0
                for index in scores.indices {
                    scores[index] = exp(3.0 * (scores[index] - maximumScore))
                    totalWeight += scores[index]
                }
                let weightOffset = pixelIndex * spatialWaves.count
                for index in scores.indices {
                    weights[weightOffset + index] = Float(scores[index] / totalWeight)
                }
            }
        }
        return Pattern(weights: weights, activityAlpha: activityAlpha)
    }
}

struct SessionSummaryScreen: View {
    let profile: ParticipantProfile
    let sessionID: UUID
    let openLiveBrainView: (UUID?, Date?, CaptureDevice) -> Void
    let openTrendReview: (UUID) -> Void
    let openProfile: () -> Void
    let runAnotherQuickScan: (RecordingSession) -> Void
    let runAnotherScan: (RecordingSession) -> Void
    let returnHome: () -> Void
    var closeReview: (() -> Void)? = nil

    @Environment(\.modelContext) private var modelContext
    @Query(sort: \RecordingSession.startedAt) private var allSessions: [RecordingSession]
    @State private var showingCalibrationConfirmation = false
    @State private var showingCalibrationResult = false
    @State private var calibrationMessage = ""
    @State private var selectedRecordingID: UUID?
    @State private var brainMeasurement: BrainSummaryMeasurement = .flow

    private var currentSession: RecordingSession? {
        allSessions.first { $0.id == (selectedRecordingID ?? sessionID) && $0.profileID == profile.id }
    }

    private var isTedProfile: Bool {
        profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare("Ted") == .orderedSame
    }

    private var sessionsToday: [RecordingSession] {
        guard let anchor = allSessions.first(where: { $0.id == sessionID && $0.profileID == profile.id }) else { return [] }
        return HealthDashboardMode.dailyScans(
            profileID: profile.id, sessionID: anchor.id, scans: allSessions, participantSessions: []
        )
    }


    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 18) {
                    if let closeReview {
                        Button(action: closeReview) {
                            Label("Back to Daily Trends", systemImage: "chevron.left")
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let currentSession {
                        Text("Recording Summary")
                            .font(.largeTitle.bold())
                        ProfileNameLabel(name: profile.name, profileID: profile.id,
                                         suffix: " · \(currentSession.startedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)

                        brainAndMetrics(for: currentSession)
                        sessionTimeline
                        sessionBrains
                    } else {
                        ContentUnavailableView(
                            "Summary unavailable",
                            systemImage: "exclamationmark.triangle",
                            description: Text("The session record could not be loaded.")
                        )
                    }

                }
                .padding()
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationBarBackButtonHidden()
        .toolbar(.hidden, for: .navigationBar)
        .safeAreaInset(edge: .top, spacing: 0) {
            AppHeader().padding().background(AppPalette.background)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                SendSummaryReportButton(enabled: currentSession != nil) {
                    try SummaryReportDocument.make(
                        scope: .recording(currentSession?.id ?? sessionID),
                        profileID: profile.id, profileName: profile.name,
                        recordings: allSessions, participantSessions: []
                    )
                }
                SummaryBottomNavigation(
                    home: returnHome,
                    trends: { openTrendReview(currentSession?.participantSessionID ?? currentSession?.id ?? sessionID) },
                    live: {
                        if let currentSession {
                            openLiveBrainView(
                                currentSession.participantSessionID,
                                currentSession.participantSessionID == nil ? currentSession.startedAt : nil,
                                currentSession.device
                            )
                        }
                    },
                    sessions: { if let currentSession { runAnotherScan(currentSession) } },
                    profile: openProfile
                )
            }
        }
        .confirmationDialog(
            "Set a provisional optical calibration?",
            isPresented: $showingCalibrationConfirmation,
            titleVisibility: .visible
        ) {
            Button("Use this head recording") {
                calibrateCurrentSession()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This uses the requested reference concentrations (42 µM HbO₂ and 18 µM HbR) to estimate a device-specific scattering value. Only do this for a recording made while wearing the device; the resulting absolute values are provisional, not clinically validated.")
        }
        .alert("Optical calibration", isPresented: $showingCalibrationResult) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(calibrationMessage)
        }
    }


    private func brainAndMetrics(for session: RecordingSession) -> some View {
        let metrics = session.summaryMetrics
        return VStack(spacing: 12) {
            Text(session.device.title).font(.headline)
            Text("Recorded \(Int(session.durationSeconds.rounded())) seconds")
                .font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .center, spacing: 14) {
                VStack(spacing: 14) {
                    summaryBrain(.flow, metrics: metrics)
                    summaryBrain(.tissueOxygen, metrics: metrics)
                }.frame(maxWidth: .infinity)
                metricGroup("Cerebral Vascular Health", color: .purple) {
                    metricRow("Brain Tissue Oxygenation", value: formatted(metrics?.tissueOxygenSaturationPercent, suffix: "%"), color: .cyan)
                    metricRow("Blood flow", value: formatted(metrics?.cerebralBloodFlowAU, suffix: "a.u."), color: AppPalette.green)
                    metricRow("HbO₂", value: formatted(metrics?.hbo2Micromolar, suffix: "µM"), color: .red)
                    metricRow("HbR", value: formatted(metrics?.hbrMicromolar, suffix: "µM"), color: .blue)
                }.frame(maxWidth: .infinity)
            }
            if session.device.includesEEG {
                if let message = session.eegUnavailableMessage {
                    VStack(spacing: 6) {
                        Text("EEG").font(.subheadline.bold()).foregroundStyle(.teal)
                        UnavailableEEGView(message: message)
                    }
                    .padding(10)
                } else {
                    HStack(alignment: .center, spacing: 14) {
                        summaryBrain(.eeg, metrics: metrics).frame(maxWidth: .infinity)
                        metricGroup("Neural Activity", color: .teal) {
                            metricRow("Alpha / beta ratio", value: BrainSummaryMeasurement.eeg.formatted(metrics?.alphaBetaRatio), color: .teal)
                            metricRow("Alpha / delta power", value: formatted(metrics?.alphaToDeltaRatio, suffix: "ratio"), color: .purple)
                            metricRow("Beta / delta power", value: formatted(metrics?.betaToDeltaRatio, suffix: "ratio"), color: .yellow)
                            if let artifactFraction = metrics?.eegArtifactFraction {
                                metricRow("EEG artifact rejected", value: formatted(artifactFraction * 100, suffix: "%"), color: .secondary)
                            }
                        }.frame(maxWidth: .infinity)
                    }
                }
            }
            HStack(alignment: .center, spacing: 14) {
                Image(systemName: "heart.fill")
                    .font(.system(size: 76)).foregroundStyle(.red)
                    .shadow(color: .red.opacity(0.25), radius: 12)
                    .frame(maxWidth: .infinity, minHeight: 135)
                    .accessibilityLabel("Heart illustration for cardiovascular health")
                metricGroup("Cardiovascular Health", color: AppPalette.cyan) {
                    metricRow("Heart rate", value: formatted(metrics?.heartRateBPM, suffix: "bpm"), color: AppPalette.cyan)
                    metricRow("Heart Rate Variability", value: formatted(metrics?.hrvRMSSDMilliseconds, suffix: "ms"), color: AppPalette.cyan)
                    metricRow("Blood oxygen saturation", value: formatted(metrics?.bloodOxygenSaturationPercent, suffix: "%"), color: .red)
                }.frame(maxWidth: .infinity)
            }
            if let summaryError = session.summaryError {
                Label("Some summary metrics could not be calculated: \(summaryError)", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(AppPalette.warning)
            }
            Text("Values are not clinically validated. This device has not been approved by the U.S. Food and Drug Administration (FDA). It is intended for general wellness use only and is not intended to diagnose, treat, cure, mitigate, or prevent any disease or disorder.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(10)
                .background(AppPalette.card)
                .clipShape(RoundedRectangle(cornerRadius: 12))

            if isTedProfile {
                Button("Calibrate oxygen estimates from this head recording") {
                    showingCalibrationConfirmation = true
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppPalette.cyan)
                .disabled(!session.device.includesFNIRS || session.nirsFilePath == nil || session.durationSeconds < 60)
            }

            if !session.qualityPassed {
                Label("Signal quality warning: \(session.qualityWarning)", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(AppPalette.warning)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding()
        .background(AppPalette.card.opacity(0.65))
        .clipShape(RoundedRectangle(cornerRadius: 18))
    }

    private func summaryBrain(_ measurement: BrainSummaryMeasurement, metrics: SessionSummaryMetrics?) -> some View {
        let value = measurement.value(in: metrics)
        let level = measurement.level(for: value)
        return VStack(spacing: 4) {
            Text(measurement.title).font(.caption.weight(.semibold))
                .foregroundStyle(measurement.color).multilineTextAlignment(.center)
            FrontalBrainImage(leftLevel: level, rightLevel: level).frame(height: 135)
            Text(measurement.formatted(value)).font(.caption.bold()).foregroundStyle(measurement.color)
        }
        .accessibilityLabel("\(measurement.title), whole-recording estimate \(measurement.formatted(value))")
    }

    private var sessionTimeline: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Today's recordings")
                .font(.headline)
            if sessionsToday.isEmpty {
                Text("No sessions from this day were found.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        ForEach(Array(sessionsToday.enumerated()), id: \.element.id) { index, session in
                            VStack(spacing: 6) {
                                Circle()
                                    .fill(session.id == currentSession?.id ? AppPalette.cyan : AppPalette.green)
                                    .frame(width: session.id == currentSession?.id ? 14 : 10)
                                Text(timelineLabel(index: index, session: session))
                                    .font(.caption.weight(session.id == currentSession?.id ? .bold : .regular))
                                Text(session.startedAt.formatted(date: .omitted, time: .shortened))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppPalette.card)
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private var sessionBrains: some View {
        let measurements = BrainSummaryMeasurement.allCases.filter {
            $0 != .eeg || sessionsToday.contains(where: { $0.device.includesEEG })
        }
        return VStack(alignment: .leading, spacing: 10) {
            Text("Brain images from today")
                .font(.headline)
            Picker("Brain measurement", selection: $brainMeasurement) {
                ForEach(measurements) { measurement in
                    Text(measurement.shortTitle).tag(measurement)
                }
            }
            .pickerStyle(.segmented)
            BrainRecordingStrip(
                observations: sessionsToday.filter { brainMeasurement != .eeg || $0.device.includesEEG }.map {
                    BrainValueObservation(
                        id: $0.id, date: $0.startedAt, value: brainMeasurement.value(in: $0.summaryMetrics),
                        unavailableMessage: brainMeasurement == .eeg ? $0.eegUnavailableMessage : nil
                    )
                },
                title: brainMeasurement.title, color: brainMeasurement.color, brainHeight: 110,
                selectedID: currentSession?.id,
                level: brainMeasurement.level, formatted: brainMeasurement.formatted,
                select: closeReview == nil ? nil : { selectedRecordingID = $0 }
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func metricRow(_ title: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
            Text(value)
                .font(.headline.monospacedDigit())
                .foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func metricGroup(
        _ title: String, color: Color, @ViewBuilder content: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.subheadline.bold()).foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true)
            Divider().overlay(color.opacity(0.4))
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(color.opacity(0.65)))
    }

    private func formatted(_ value: Double?, suffix: String) -> String {
        BrainValueFormatting.string(value, suffix: suffix, decimals: suffix == "ratio" ? 2 : 1)
    }

    private func calibrateCurrentSession() {
        guard let session = currentSession,
              let nirsPath = session.nirsFilePath
        else {
            calibrationMessage = "The recording files for this session could not be found."
            showingCalibrationResult = true
            return
        }
        do {
            let metrics = try SessionSummaryAnalyzer.recalibrateAndAnalyze(
                device: session.device,
                nirsURL: URL(fileURLWithPath: nirsPath),
                eegURL: session.eegFilePath.map { URL(fileURLWithPath: $0) },
                duration: session.durationSeconds
            )
            let encoded = try JSONEncoder().encode(metrics)
            guard let json = String(data: encoded, encoding: .utf8) else {
                throw NSError(
                    domain: "fNIIRSCalibration",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "The recalculated summary could not be saved."]
                )
            }
            var recording = try RecordingDataFile.read(from: URL(fileURLWithPath: nirsPath))
            recording.summaryMetrics = metrics
            recording.summaryError = nil
            try recording.write(to: URL(fileURLWithPath: nirsPath))
            session.summaryMetricsJSON = json
            session.summaryError = nil
            try modelContext.save()
            calibrationMessage = "A provisional calibration was saved for \(session.device.title). HbO₂ and HbR were anchored to the requested 42 µM and 18 µM reference values. Please treat subsequent absolute values as experimental."
        } catch {
            calibrationMessage = error.localizedDescription
        }
        showingCalibrationResult = true
    }

    private func timelineLabel(index: Int, session: RecordingSession) -> String {
        guard index > 0, let first = sessionsToday.first else { return "Baseline" }
        let elapsedMinutes = max(1, Int(session.startedAt.timeIntervalSince(first.startedAt) / 60))
        return "+\(elapsedMinutes) min"
    }

}
