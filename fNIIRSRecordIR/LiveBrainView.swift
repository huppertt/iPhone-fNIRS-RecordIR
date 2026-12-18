import Foundation
import Combine
import MuseKit
import MendiSereniBrainKit
import SwiftData
import SwiftUI

enum LiveBrainMeasurement: String, CaseIterable, Identifiable {
    case heartRate
    case tissueOxygen
    case bloodFlow
    case alphaPower
    case betaPower
    case alphaBetaRatio

    var id: String { rawValue }

    var title: String {
        switch self {
        case .heartRate: "Heart rate"
        case .tissueOxygen: "Tissue oxygen"
        case .bloodFlow: "Cerebral blood flow"
        case .alphaPower: "Alpha / delta power"
        case .betaPower: "Beta / delta power"
        case .alphaBetaRatio: "Alpha / beta ratio"
        }
    }

    var suffix: String {
        switch self {
        case .heartRate: "bpm"
        case .tissueOxygen: "%"
        case .bloodFlow: "a.u."
        case .alphaPower, .betaPower, .alphaBetaRatio: "ratio"
        }
    }

    var color: Color {
        switch self {
        case .heartRate: AppPalette.cyan
        case .tissueOxygen: .blue
        case .bloodFlow: AppPalette.green
        case .alphaPower: .purple
        case .betaPower: .yellow
        case .alphaBetaRatio: .cyan
        }
    }

    var decimalPlaces: Int {
        switch self {
        case .alphaPower, .betaPower, .alphaBetaRatio: 2
        case .heartRate, .tissueOxygen, .bloodFlow: 1
        }
    }

    func value(in metrics: SessionSummaryMetrics) -> Double? {
        switch self {
        case .heartRate: metrics.heartRateBPM
        case .tissueOxygen: metrics.tissueOxygenSaturationPercent
        case .bloodFlow: metrics.cerebralBloodFlowAU
        case .alphaPower: metrics.alphaToDeltaRatio
        case .betaPower: metrics.betaToDeltaRatio
        case .alphaBetaRatio:
            metrics.alphaBetaRatio
        }
    }
}

struct LiveBrainMetricSample: Identifiable {
    let id = UUID()
    let elapsedSeconds: Int
    let measurement: LiveBrainMeasurement
    let value: Double
}

@MainActor
final class LiveBrainController: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var isPaused = false
    @Published private(set) var hasUnsavedRecording = false
    @Published private(set) var leftFlowLevel: Double?
    @Published private(set) var rightFlowLevel: Double?
    @Published private(set) var metrics: SessionSummaryMetrics?
    @Published private(set) var firstLiveValues: [LiveBrainMeasurement: Double] = [:]
    @Published private(set) var metricHistory: [LiveBrainMetricSample] = []
    @Published private(set) var elapsedSeconds = 0
    @Published private(set) var statusMessage = "Start to begin live monitoring."
    @Published private(set) var errorMessage: String?

    private let windowDuration: TimeInterval = 30
    private var startedAt: Date?
    private var timer: Timer?
    private var device: CaptureDevice?
    private var museRecordingDirectory: URL?
    private var recording = LiveBrainRecording()
    private var activeDuration: TimeInterval = 0
    private var segmentOffset: TimeInterval = 0
    private var pendingSegment = false
    private var leftFlowHistory: [Double] = []
    private var rightFlowHistory: [Double] = []

    func start(device: CaptureDevice) {
        guard !isRunning else { return }
        guard !hasUnsavedRecording || isPaused else {
            errorMessage = "Save the stopped recording before starting another."
            return
        }
        if pendingSegment {
            do { try retainSegment() } catch {
                errorMessage = error.localizedDescription
                return
            }
        }
        errorMessage = nil
        if !isPaused {
            metrics = nil
            firstLiveValues = [:]
            metricHistory = []
            elapsedSeconds = 0
            activeDuration = 0
            recording = LiveBrainRecording()
            leftFlowHistory = []
            rightFlowHistory = []
            leftFlowLevel = nil
            rightFlowLevel = nil
        }

        if device.usesMuseKit {
            let muse = DeviceRuntime.muse
            guard muse.connectedDeviceName != nil else {
                errorMessage = "Connect a Muse headset before starting Live Brain View."
                statusMessage = "Muse is not connected."
                return
            }
            guard !muse.isRecording else {
                errorMessage = "Muse is already recording another session. Stop that session before starting Live Brain View."
                statusMessage = "Muse is busy."
                return
            }
            let configuration = MuseTaskConfiguration(
                record: MuseRecordFlags(nirs: device.includesFNIRS, eeg: device.includesEEG, accel: false),
                enableRealtimeProcessing: true,
                enableNeuroFeedback: false,
                expectedEvents: []
            )
            guard let directory = muse.startRecording(
                taskName: "live-brain-view-\(UUID().uuidString)",
                configuration: configuration
            ) else {
                errorMessage = "MuseKit could not start the live stream."
                statusMessage = "Could not start Muse."
                return
            }
            museRecordingDirectory = directory
            muse.recordEvent(label: "live_brain_view_start", type: .startAcquisition)
        } else {
            let mendi = MendiManager.shared
            guard (!device.includesFNIRS || mendi.isConnected),
                  (!device.includesEEG || EEGManager.shared.isConnected)
            else {
                errorMessage = "A selected recording device is disconnected."
                statusMessage = "A selected device is not connected."
                return
            }
            if device.includesFNIRS { mendi.startCollection() }
            if device.includesEEG {
                EEGManager.shared.startCollection()
            }
        }

        self.device = device
        startedAt = .now
        segmentOffset = activeDuration
        pendingSegment = true
        hasUnsavedRecording = true
        isRunning = true
        isPaused = false
        statusMessage = "Values will appear once we collect a bit of data… please hold still."
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshLiveMetrics()
            }
        }
    }

    func pause() {
        guard isRunning else { return }
        timer?.invalidate()
        timer = nil
        activeDuration += Date().timeIntervalSince(startedAt ?? .now)
        elapsedSeconds = Int(activeDuration)
        isRunning = false
        isPaused = true
        if device?.usesMuseKit == true {
            DeviceRuntime.muse.stopRecording()
        } else {
            if device?.includesFNIRS == true { MendiManager.shared.stopCollection() }
            if device?.includesEEG == true {
                EEGManager.shared.stopCollection()
            }
        }
        do {
            try retainSegment()
            statusMessage = "Recording paused. Resume to continue this session."
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = "Recording paused; samples retained for retry."
        }
    }

    @discardableResult
    func stopAndSave(
        profileID: UUID, profileName: String, participantSessionID: UUID?,
        qualityPassed: Bool, qualityWarning: String, modelContext: ModelContext
    ) -> Bool {
        pause()
        guard hasUnsavedRecording, let device else { return true }
        do {
            if pendingSegment { try retainSegment() }
            try recording.save(
                profileID: profileID, profileName: profileName, participantSessionID: participantSessionID,
                device: device, duration: activeDuration, qualityPassed: qualityPassed,
                qualityWarning: qualityWarning, modelContext: modelContext
            )
            hasUnsavedRecording = false
            isPaused = false
            let missingWarning = recording.missingSamplesWarning(for: device)
            errorMessage = missingWarning
            statusMessage = "Recording saved to \(profileName)'s profile. \(missingWarning ?? "")"
            return true
        } catch {
            errorMessage = "Could not save live recording: \(error.localizedDescription)"
            statusMessage = "Recording stopped. Resume to collect more samples or tap Stop Recording to retry saving."
            isPaused = true
            return false
        }
    }

    private func retainSegment() throws {
        guard pendingSegment, let device else { return }
        let snapshot = device.usesMuseKit
            ? try museSnapshot(fullRecording: true)
            : mendiSnapshot(device: device, fullRecording: true)
        guard let snapshot else { throw LiveBrainRecording.LiveRecordingError.noSamples }
        try recording.append(nirs: snapshot.nirs, eeg: snapshot.eeg, offset: segmentOffset)
        pendingSegment = false
        if let directory = museRecordingDirectory {
            do { try FileManager.default.removeItem(at: directory) } catch {
                NSLog("Live Muse temporary recording retained at %@: %@", directory.path, error.localizedDescription)
            }
            museRecordingDirectory = nil
        }
    }

    private func refreshLiveMetrics() {
        guard isRunning, let device, let startedAt else { return }
        elapsedSeconds = Int(activeDuration + Date().timeIntervalSince(startedAt))

        do {
            let snapshot: (nirs: [String: [Double]]?, eeg: [String: [Double]]?, duration: TimeInterval)?
            if device.usesMuseKit {
                snapshot = try museSnapshot()
            } else {
                snapshot = mendiSnapshot(device: device)
            }
            guard let snapshot else {
                statusMessage = "Values will appear once we collect a bit of data… please hold still."
                return
            }
            let updatedMetrics = try SessionSummaryAnalyzer.analyzeLive(
                device: device,
                nirsColumns: snapshot.nirs,
                eegColumns: snapshot.eeg,
                duration: snapshot.duration
            )
            metrics = updatedMetrics
            if let columns = snapshot.nirs {
                let flow = try SessionSummaryAnalyzer.liveRegionalFlow(
                    device: device, columns: columns, duration: snapshot.duration
                )
                leftFlowLevel = Self.flowLevel(flow.left, history: &leftFlowHistory)
                rightFlowLevel = Self.flowLevel(flow.right, history: &rightFlowHistory)
            }
            for measurement in LiveBrainMeasurement.allCases {
                if let value = measurement.value(in: updatedMetrics), value.isFinite {
                    if firstLiveValues[measurement] == nil { firstLiveValues[measurement] = value }
                    metricHistory.append(
                        LiveBrainMetricSample(
                            elapsedSeconds: elapsedSeconds,
                            measurement: measurement,
                            value: value
                        )
                    )
                }
            }
            if metricHistory.count > 1_800 {
                metricHistory.removeFirst(metricHistory.count - 1_800)
            }
            errorMessage = nil
            statusMessage = "Live values use the most recent \(Int(windowDuration)) seconds and refresh once per second."
        } catch {
            statusMessage = metrics == nil
                ? "Values will appear once we collect a bit of data… please hold still."
                : "Waiting for enough clean samples to calculate live values."
            errorMessage = error.localizedDescription
        }
    }

    /// Retains the original Muse color sensitivity after the affine display normalization.
    /// No synthetic oscillation is added to the signal.
    static func flowLevel(_ value: Double?, history: inout [Double]) -> Double? {
        guard let value, value.isFinite else { return nil }
        history.append(value)
        if history.count > 60 { history.removeFirst(history.count - 60) }
        let center = history.reduce(0, +) / Double(history.count)
        let spread = sqrt(history.reduce(0) { $0 + pow($1 - center, 2) } / Double(history.count))
        let span = max(
            abs(center - SessionSummaryMetrics.museFlowOffset) * (history.count < 10 ? 0.15 : 0.02),
            spread * 2, 1e-8 * SessionSummaryMetrics.museFlowScale / 1_000_000
        )
        return min(1, max(0, 0.5 + 0.5 * (value - center) / span))
    }

    private func mendiSnapshot(
        device: CaptureDevice,
        fullRecording: Bool = false
    ) -> (nirs: [String: [Double]]?, eeg: [String: [Double]]?, duration: TimeInterval)? {
        let mendi = MendiManager.shared
        let headers = [
            "uncorrected_660_left", "uncorrected_805_left", "uncorrected_660_right",
            "uncorrected_805_right", "uncorrected_660_short", "uncorrected_805_short",
            "ambient_left", "ambient_right", "ambient_short",
            "corrected_660_left", "corrected_805_left", "corrected_660_right",
            "corrected_805_right", "corrected_660_short", "corrected_805_short",
            "hbo_left", "hbr_left", "hbo_right", "hbr_right", "hbo_short", "hbr_short",
            "event_marker",
        ]
        var nirsColumns: [String: [Double]]?
        var duration: TimeInterval = 0
        if device.includesFNIRS {
            let sourceColumns = mendi.rawUncorrected + mendi.ambient + Array(mendi.data.prefix(13))
            if sourceColumns.count == headers.count,
               let totalCount = sourceColumns.map(\.count).min(),
               totalCount >= (fullRecording ? 2 : Int(8 * 31.2)) {
                let sampleRate = 31.2
                let windowCount = fullRecording ? totalCount : Int(windowDuration * sampleRate)
                let startIndex = max(0, totalCount - windowCount)
                let count = totalCount - startIndex
                var columns = Dictionary(uniqueKeysWithValues: zip(headers, sourceColumns).map {
                    ($0.0, Array($0.1[startIndex..<totalCount]))
                })
                columns["time"] = (0..<count).map { Double($0) / sampleRate }
                nirsColumns = columns
                duration = Double(count) / sampleRate
            } else if !fullRecording {
                return nil
            }
        }

        var eegColumns: [String: [Double]]?
        if device.includesEEG {
            let eegValues = EEGManager.shared.eegdata
            let eegCount = fullRecording ? eegValues.count : min(eegValues.count, Int(windowDuration * 250.12))
            if eegCount >= (fullRecording ? 2 : 256) {
                eegColumns = [
                    "value": Array(eegValues.suffix(eegCount)),
                    "time": (0..<eegCount).map { Double($0) / 250.12 },
                ]
                duration = max(duration, Double(eegCount) / 250.12)
            }
        }
        return (nirsColumns, eegColumns, duration)
    }

    private func museSnapshot(fullRecording: Bool = false) throws -> (
        nirs: [String: [Double]]?,
        eeg: [String: [Double]]?,
        duration: TimeInterval
    )? {
        guard let directory = museRecordingDirectory else { return nil }
        var nirsColumns: [String: [Double]]?
        var duration: TimeInterval = 0
        if device?.includesFNIRS == true {
            let opticsURL = directory.appendingPathComponent("optics.csv")
            if FileManager.default.fileExists(atPath: opticsURL.path) {
                let columns = try Self.readRecentCSVColumns(at: opticsURL, windowDuration: fullRecording ? .infinity : windowDuration)
                if let times = columns["time"], times.count >= 2,
                   let firstTime = times.first, let lastTime = times.last,
                   lastTime - firstTime >= (fullRecording ? 0 : 8) {
                    duration = lastTime - firstTime
                    nirsColumns = columns
                }
            }
            if nirsColumns == nil && !fullRecording { return nil }
        }

        let eegURL = directory.appendingPathComponent("eeg.csv")
        let eegColumns: [String: [Double]]?
        if FileManager.default.fileExists(atPath: eegURL.path) {
            let parsed = try Self.readRecentCSVColumns(at: eegURL, windowDuration: fullRecording ? .infinity : windowDuration)
            let sampleCount = parsed.values.map(\.count).min() ?? 0
            eegColumns = sampleCount >= (fullRecording ? 2 : 256) ? parsed : nil
            if let eegTimes = parsed["time"], let first = eegTimes.first, let last = eegTimes.last {
                duration = max(duration, last - first)
            }
        } else {
            eegColumns = nil
        }
        return (nirsColumns, eegColumns, duration)
    }

    static func readRecentCSVColumns(
        at url: URL,
        windowDuration: TimeInterval
    ) throws -> [String: [Double]] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        guard fileSize > 0 else { return [:] }

        handle.seek(toFileOffset: 0)
        let headerData = handle.readData(ofLength: 4096)
        guard let headerText = String(data: headerData, encoding: .utf8),
              let headerLine = headerText.split(whereSeparator: \.isNewline).first
        else {
            throw LiveBrainError.invalidCSV(url.lastPathComponent)
        }
        let headers = headerLine.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard headers.contains("time"), Set(headers).count == headers.count else {
            throw LiveBrainError.invalidCSV(url.lastPathComponent)
        }
        let tailSize: UInt64 = 1_048_576
        let offset = windowDuration.isInfinite ? 0 : fileSize > tailSize ? fileSize - tailSize : 0
        handle.seek(toFileOffset: offset)
        var tail = handle.readDataToEndOfFile()
        if offset > 0, let newline = tail.firstIndex(of: 0x0A) {
            tail = Data(tail[tail.index(after: newline)...])
        }
        guard let text = String(data: tail, encoding: .utf8) else {
            throw LiveBrainError.invalidCSV(url.lastPathComponent)
        }

        var columns = Dictionary(uniqueKeysWithValues: headers.map { ($0, [Double]()) })
        let lines = text.split(whereSeparator: \.isNewline)
        for (index, line) in lines.enumerated() {
            if offset == 0 && index == 0 { continue }
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            let values = fields.compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard fields.count == headers.count, values.count == headers.count,
                  values.allSatisfy(\.isFinite) else {
                // A running CSV writer may not have finished its final row yet.
                if !windowDuration.isInfinite, index == lines.count - 1,
                   !text.hasSuffix("\n") { continue }
                throw LiveBrainError.invalidCSV(url.lastPathComponent)
            }
            for (index, header) in headers.enumerated() {
                columns[header, default: []].append(values[index])
            }
        }

        guard let times = columns["time"], let lastTime = times.last else { return columns }
        let firstIndex = times.firstIndex { lastTime - $0 <= windowDuration } ?? 0
        for header in headers {
            let values = columns[header, default: []]
            columns[header] = Array(values[firstIndex...])
        }
        return columns
    }

    private enum LiveBrainError: LocalizedError {
        case invalidCSV(String)

        var errorDescription: String? {
            switch self {
            case .invalidCSV(let fileName):
                "Live Muse data in \(fileName) could not be read."
            }
        }
    }
}

struct LiveBrainView: View {
    let profileID: UUID
    let profileName: String
    let participantSessionID: UUID?
    let sessionDay: Date?
    let device: CaptureDevice
    let returnWelcome: () -> Void
    let runAnotherScan: () -> Void
    let openTrends: () -> Void
    let openProfile: () -> Void
    let qualityPassed: Bool
    let qualityWarning: String

    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var controller = LiveBrainController()
    @State private var selectedMeasurement: LiveBrainMeasurement?
    @State private var eegMeasurement: LiveBrainMeasurement = .alphaPower

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.015, green: 0.045, blue: 0.09), .black],
                startPoint: .top, endPoint: .bottom
            ).ignoresSafeArea()
            ScrollView {
                VStack(spacing: 14) {
                    brandHeader
                    VStack(spacing: 3) {
                        Text("Live Brain View").font(.title.bold())
                        Text("Real-time Brain Activity & Oxygenation")
                            .font(.subheadline).foregroundStyle(.cyan.opacity(0.75))
                    }
                    recordingStatus
                    LiveFrontalBrainView(
                        leftLevel: controller.leftFlowLevel,
                        rightLevel: controller.rightFlowLevel,
                        includesFNIRS: device.includesFNIRS
                    )
                    .frame(height: 230)
                    if controller.isRunning && controller.metrics == nil {
                        Text("Values will be shown after we collect a few seconds of data.")
                            .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    HStack(alignment: .top, spacing: 8) {
                        metricCard(.tissueOxygen, title: "Brain Tissue Oxygenation", symbol: "brain.head.profile", tint: .cyan)
                        metricCard(.bloodFlow, title: "Cerebral Blood Flow", symbol: "square.3.layers.3d", tint: .purple)
                        metricCard(.alphaBetaRatio, title: "Alpha / Beta Ratio", symbol: "waveform.path", tint: .teal)
                    }
                    eegPanel
                    HStack {
                        ProfileNameLabel(name: profileName, profileID: profileID).lineLimit(1)
                        Spacer()
                        DeviceBatteryStatusView(device: device)
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    if let errorMessage = controller.errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(AppPalette.warning)
                    }
                    Text(controller.statusMessage).font(.caption2).foregroundStyle(.secondary)
                    Text("Estimated signals, not a diagnosis. Colors adapt to recent flow variation; they do not indicate clinical severity.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                recordingControls.padding(.horizontal, 14).padding(.vertical, 8)
                bottomNavigation
            }
            .background(Color(red: 0.015, green: 0.035, blue: 0.065))
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .sheet(item: $selectedMeasurement) { measurement in
            LiveBrainMetricTimeCourseView(
                measurement: measurement,
                samples: controller.metricHistory,
                isRunning: controller.isRunning,
                close: { selectedMeasurement = nil }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { controller.pause() }
        }
        .onDisappear { saveRecording() }
    }

    private var brandHeader: some View {
        AppHeader()
    }

    private var recordingStatus: some View {
        HStack {
            HStack(spacing: 6) {
                Circle().fill(controller.isRunning ? .mint : .gray).frame(width: 8, height: 8)
                Text(controller.isRunning ? "Recording Live" : controller.isPaused ? "Paused" : "Ready")
                Text("| \(elapsedTime)").monospacedDigit()
            }
            .font(.caption.weight(.semibold))
            .padding(9)
            .background(.teal.opacity(0.18), in: Capsule())
            Spacer(minLength: 4)
            Label(qualityPassed ? "Contact checked" : "Check contact", systemImage: "antenna.radiowaves.left.and.right")
                .font(.caption2)
                .foregroundStyle(qualityPassed ? .mint : .orange)
        }
    }

    private var elapsedTime: String {
        let minutes = controller.elapsedSeconds / 60
        let seconds = controller.elapsedSeconds % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    private var recordingControls: some View {
        HStack(spacing: 12) {
            if controller.isRunning || controller.isPaused {
                Button {
                    if controller.isRunning { controller.pause() } else { controller.start(device: device) }
                } label: {
                    Label(controller.isRunning ? "Pause" : "Resume", systemImage: controller.isRunning ? "pause.fill" : "play.fill")
                        .frame(maxWidth: .infinity).padding(.vertical, 13)
                }
                .buttonStyle(.bordered)
                Button { saveRecording() } label: {
                    Label("Stop Recording", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity).padding(.vertical, 13)
                }
                .buttonStyle(.borderedProminent).tint(.red)
            } else {
                Button {
                    if controller.hasUnsavedRecording { saveRecording() } else { controller.start(device: device) }
                } label: {
                    Label(
                        controller.hasUnsavedRecording ? "Save recording" : "Start Recording",
                        systemImage: controller.hasUnsavedRecording ? "square.and.arrow.down" : "record.circle"
                    ).frame(maxWidth: .infinity).padding(.vertical, 13)
                }
                .buttonStyle(.borderedProminent).tint(.cyan).foregroundStyle(.black)
            }
        }
        .font(.subheadline.weight(.semibold))
    }

    private var eegPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Live Signal").font(.subheadline.bold())
                Spacer()
                Picker("EEG band", selection: $eegMeasurement) {
                    Text("Alpha").tag(LiveBrainMeasurement.alphaPower)
                    Text("Beta").tag(LiveBrainMeasurement.betaPower)
                }
                .pickerStyle(.segmented).frame(maxWidth: 160)
            }
            if device.includesEEG {
                Text("\(eegMeasurement == .alphaPower ? "Alpha" : "Beta") / delta power · updates once per second")
                    .font(.caption2).foregroundStyle(.secondary)
                if controller.metricHistory.contains(where: { $0.measurement == eegMeasurement }) {
                    LiveMetricChart(
                        values: controller.metricHistory.filter { $0.measurement == eegMeasurement }.suffix(60).map(\.value),
                        color: .cyan
                    )
                    .frame(height: 100)
                } else {
                    Text("Waiting for enough clean EEG samples.")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 65)
                }
            } else {
                Text("EEG is not enabled for this device.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.cyan.opacity(0.35)))
    }

    private func metricCard(
        _ measurement: LiveBrainMeasurement, title: String, symbol: String, tint: Color
    ) -> some View {
        let value = controller.metrics.flatMap(measurement.value(in:))
        let baseline = controller.firstLiveValues[measurement]
        let change = value.flatMap { value in
            baseline.flatMap { $0.isFinite && abs($0) > 1e-9 ? (value - $0) / abs($0) * 100 : nil }
        }
        let available = measurement == .alphaBetaRatio ? device.includesEEG : device.includesFNIRS
        return Button {
            selectedMeasurement = measurement
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                Image(systemName: symbol).font(.title3).foregroundStyle(tint)
                Text(title).font(.caption.weight(.semibold)).frame(height: 28, alignment: .top)
                Text(measurement == .bloodFlow
                    ? change.map { String(format: "%+.1f%%", $0) } ?? "—"
                    : value.flatMap { $0.isFinite ? String(format: "%.*f", measurement.decimalPlaces, $0) : nil } ?? "—")
                    .font(.system(size: 27, weight: .bold, design: .rounded).monospacedDigit())
                    .minimumScaleFactor(0.5).lineLimit(1)
                Text(available
                    ? measurement == .bloodFlow ? "vs. first live value" : measurement.suffix
                    : "Not enabled").font(.system(size: 9)).foregroundStyle(.secondary)
                Text(measurement == .bloodFlow
                    ? value.map { String(format: "%.3g a.u.", $0) } ?? "—"
                    : change.map { String(format: "%+.1f%%", $0) } ?? "—")
                    .font(.caption.bold()).foregroundStyle(.mint)
                Text(measurement == .bloodFlow ? "Flow estimate" : "vs. first live value")
                    .font(.system(size: 9)).foregroundStyle(.secondary)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(tint.opacity(0.8), lineWidth: 1.5))
            .shadow(color: tint.opacity(0.2), radius: 8)
        }
        .buttonStyle(.plain)
        .disabled(!available)
        .accessibilityLabel("Show live time course for \(measurement.title)")
    }

    private var bottomNavigation: some View {
        HStack(spacing: 0) {
            navigationItem("Home", symbol: "house", action: returnWelcome)
            navigationItem("Trends", symbol: "chart.bar", action: openTrends)
            navigationItem("Live View", symbol: "brain.head.profile", selected: true) {
                controller.start(device: device)
            }
            navigationItem("Sessions", symbol: "calendar", action: runAnotherScan)
            navigationItem("Profile", symbol: "person.crop.circle", action: openProfile)
        }
        .padding(.top, 12).padding(.bottom, 8)
        .background(Color(red: 0.015, green: 0.035, blue: 0.065))
        .overlay(alignment: .top) { Rectangle().fill(.cyan.opacity(0.25)).frame(height: 1) }
        .disabled(controller.isRunning)
        .opacity(controller.isRunning ? 0.4 : 1)
    }

    private func navigationItem(
        _ title: String, symbol: String, selected: Bool = false, action: @escaping () -> Void
    ) -> some View {
        Button {
            if saveRecording() { action() }
        } label: {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.title2)
                Text(title).font(.system(size: 10, weight: .medium))
            }
            .foregroundStyle(selected ? .cyan : .white.opacity(0.7))
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.plain)
    }

    @discardableResult
    private func saveRecording() -> Bool {
        controller.stopAndSave(
            profileID: profileID, profileName: profileName, participantSessionID: participantSessionID,
            qualityPassed: qualityPassed, qualityWarning: qualityWarning, modelContext: modelContext
        )
    }
}

private struct LiveFrontalBrainView: View {
    let leftLevel: Double?
    let rightLevel: Double?
    let includesFNIRS: Bool

    var body: some View {
        GeometryReader { geometry in
            let size = min(geometry.size.height, geometry.size.width - 35)
            HStack(spacing: 8) {
                ZStack {
                    FrontalBrainImage(leftLevel: leftLevel, rightLevel: rightLevel)
                    VStack {
                        Spacer()
                        HStack {
                            Text("L · Frontal")
                            Spacer()
                            Text("R · Frontal")
                        }.font(.caption2.weight(.semibold)).foregroundStyle(.cyan.opacity(0.9))
                    }
                }
                .frame(width: size, height: size)
                .animation(.easeInOut(duration: 0.7), value: leftLevel)
                .animation(.easeInOut(duration: 0.7), value: rightLevel)
                VStack(spacing: 5) {
                    Text("Higher").font(.system(size: 9))
                    RoundedRectangle(cornerRadius: 8)
                        .fill(LinearGradient(
                            colors: [.red, .orange, .yellow, .green, .cyan, .blue],
                            startPoint: .top, endPoint: .bottom
                        ))
                        .frame(width: 12, height: 120)
                    Text("Lower").font(.system(size: 9))
                }
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityLabel(includesFNIRS
            ? "Left and right frontal blood flow. Color shows relative flow variation."
            : "Frontal brain illustration. fNIRS is not enabled.")
    }

}

private struct LiveBrainMetricTimeCourseView: View {
    let measurement: LiveBrainMeasurement
    let samples: [LiveBrainMetricSample]
    let isRunning: Bool
    let close: () -> Void

    private var values: [Double] {
        samples.filter { $0.measurement == measurement }.map(\.value)
    }

    private var currentValue: Double? { values.last }

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(measurement.title)
                            .font(.title2.bold())
                        Text(isRunning ? "Live · updates once per second" : "Monitoring paused")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .font(.headline)
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .background(AppPalette.card, in: Circle())
                    }
                    .accessibilityLabel("Close time-course chart")
                }

                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(currentValue.map { String(format: "%.2f", $0) } ?? "—")
                        .font(.system(size: 36, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(measurement.color)
                    Text(measurement.suffix)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                LiveMetricChart(
                    values: values,
                    color: measurement.color
                )
                .frame(minHeight: 180)
                .accessibilityLabel("Live time-course graph for \(measurement.title)")

                Text("\(values.count) measurements · \(values.count) seconds sampled")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(22)
        }
    }
}

private struct LiveMetricChart: View {
    let values: [Double]
    let color: Color

    private var bounds: (minimum: Double, maximum: Double) {
        guard let low = values.min(), let high = values.max() else { return (0, 1) }
        let padding = max((high - low) * 0.18, abs((high + low) / 2) * 0.003, 0.001)
        return (low - padding, high + padding)
    }

    var body: some View {
        GeometryReader { geometry in
            let plot = CGRect(
                x: 58,
                y: 16,
                width: max(1, geometry.size.width - 72),
                height: max(1, geometry.size.height - 48)
            )
            let range = max(bounds.maximum - bounds.minimum, 1e-9)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 14)
                    .fill(AppPalette.card.opacity(0.75))
                ForEach(0..<4, id: \.self) { index in
                    let y = plot.minY + CGFloat(index) * plot.height / 3
                    Path { path in
                        path.move(to: CGPoint(x: plot.minX, y: y))
                        path.addLine(to: CGPoint(x: plot.maxX, y: y))
                    }
                    .stroke(.white.opacity(0.1), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    Text(String(format: "%.2f", bounds.maximum - Double(index) * range / 3))
                        .font(.system(size: 9, design: .rounded).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .position(x: 29, y: y)
                }
                if values.count > 1 {
                    Path { path in
                        for index in values.indices {
                            let x = plot.minX + CGFloat(index) / CGFloat(values.count - 1) * plot.width
                            let normalized = (values[index] - bounds.minimum) / range
                            let y = plot.maxY - CGFloat(normalized) * plot.height
                            let point = CGPoint(x: x, y: y)
                            if index == values.startIndex {
                                path.move(to: point)
                            } else {
                                path.addLine(to: point)
                            }
                        }
                    }
                    .stroke(color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                } else if let value = values.first {
                    let normalized = (value - bounds.minimum) / range
                    Circle()
                        .fill(color)
                        .frame(width: 8, height: 8)
                        .position(x: plot.midX, y: plot.maxY - CGFloat(normalized) * plot.height)
                }
                Text("Earlier")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .position(x: plot.minX + 20, y: plot.maxY + 20)
                Text("Now")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .position(x: plot.maxX - 18, y: plot.maxY + 20)
            }
        }
    }
}
