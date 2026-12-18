import Combine
import Foundation
import MuseKit
import MendiSereniBrainKit
import SwiftData

struct SignalCheckResult {
    let passed: Bool
    let summary: String
    let channels: [(name: String, result: String, passed: Bool)]
}

/// Owns the timed hardware quality check shown before a capture session.
@MainActor
final class SignalCheckController: ObservableObject {
    @Published private(set) var isChecking = false
    @Published private(set) var secondsRemaining = 0
    @Published private(set) var result: SignalCheckResult?
    @Published private(set) var connectionError: String?

    static let duration: TimeInterval = 10
    private var countdownTimer: Timer?
    private var samplePollTimer: Timer?
    private var sampleTimes: [Double] = []
    private var lastSampleIndex = -1
    private var device: CaptureDevice?

    func start(device: CaptureDevice) {
        guard !isChecking else { return }
        self.device = device
        result = nil
        connectionError = nil
        secondsRemaining = Int(Self.duration)

        if device.usesMuseKit {
            let muse = DeviceRuntime.muse
            guard muse.connectedDeviceName != nil else {
                connectionError = "Connect a Muse headset before checking signal quality."
                return
            }
            isChecking = true
            countdownTimer?.invalidate()
            countdownTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.secondsRemaining -= 1
                    if self.secondsRemaining <= 0 {
                        self.countdownTimer?.invalidate()
                        self.countdownTimer = nil
                    }
                }
            }
            muse.runSignalCheck(duration: Self.duration) { [weak self] passed in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.countdownTimer?.invalidate()
                    self.countdownTimer = nil
                    self.isChecking = false
                    self.secondsRemaining = 0
                    let report = muse.lastSignalQualityReport
                    var channels: [(name: String, result: String, passed: Bool)] = []
                    if device.includesFNIRS {
                        channels.append(contentsOf: (report?.fnirs?.channels ?? []).map { channel in
                            (channel.channel.displayName, String(describing: channel.level), channel.isGood)
                        })
                    }
                    if device.includesEEG, let eeg = report?.eeg, !eeg.isPlaceholder {
                        channels.append(contentsOf: eeg.electrodes.map { electrode in
                            (
                                "EEG \(electrode.electrode.displayName)",
                                String(format: "%.0f µV · %@", electrode.stdMicrovolts, String(describing: electrode.level)),
                                electrode.isGood
                            )
                        })
                    }
                    if device.includesFNIRS && device.includesEEG {
                        // Only the feedback is grouped; acquisition, analysis, and the
                        // overall quality gate still use every original channel.
                        channels = [
                            Self.museFeedback(
                                name: "Left EEG (TP9)",
                                contacts: [report?.eeg.quality(for: .tp9)?.isGood]
                            ),
                            Self.museFeedback(
                                name: "Left fNIRS (short + long)",
                                contacts: [
                                    report?.fnirs?.quality(for: .leftShort)?.isGood,
                                    report?.fnirs?.quality(for: .leftLong)?.isGood
                                ]
                            ),
                            Self.museFeedback(
                                name: "Forehead EEG (AF7 + AF8)",
                                contacts: [
                                    report?.eeg.quality(for: .af7)?.isGood,
                                    report?.eeg.quality(for: .af8)?.isGood
                                ]
                            ),
                            Self.museFeedback(
                                name: "Right fNIRS (short + long)",
                                contacts: [
                                    report?.fnirs?.quality(for: .rightShort)?.isGood,
                                    report?.fnirs?.quality(for: .rightLong)?.isGood
                                ]
                            ),
                            Self.museFeedback(
                                name: "Right EEG (TP10)",
                                contacts: [report?.eeg.quality(for: .tp10)?.isGood]
                            )
                        ]
                    }
                    let eegReport = report?.eeg
                    let selectedReportPassed =
                        (!device.includesFNIRS || (report?.fnirs?.allGood == true)) &&
                        (!device.includesEEG && device.includesFNIRS ||
                         (device.includesEEG && eegReport?.isPlaceholder == false && eegReport?.passed == true))
                    let summary = report == nil
                        ? "The MUSE signal quality check did not return a complete report."
                        : report?.eeg.isLikelyUpsideDown == true
                            ? "The MUSE headband appears upside down. Check its orientation and try again."
                        : selectedReportPassed
                            ? "\(device.subtitle) signal quality looks good. You can continue."
                            : "One or more selected sensors need adjustment."
                    self.record(SignalCheckResult(
                        passed: report != nil && selectedReportPassed,
                        summary: summary,
                        channels: channels
                    ))
                }
            }
            return
        }

        guard (!device.includesFNIRS || MendiManager.shared.isConnected),
              (!device.includesEEG || EEGManager.shared.isConnected)
        else {
            connectionError = "Connect all selected devices before checking signal quality."
            return
        }

        sampleTimes = []
        lastSampleIndex = -1
        isChecking = true
        if device.includesFNIRS { MendiManager.shared.startCollection() }
        if device.includesEEG {
            EEGManager.shared.startCollection()
        }

        samplePollTimer?.invalidate()
        if device.includesFNIRS {
            samplePollTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in self?.pollMendiSamples() }
            }
        }
        countdownTimer?.invalidate()
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.secondsRemaining -= 1
                if self.secondsRemaining <= 0 {
                    self.countdownTimer?.invalidate()
                    self.countdownTimer = nil
                    self.finishMendiCheck()
                }
            }
        }
    }

    func cancel() {
        countdownTimer?.invalidate()
        samplePollTimer?.invalidate()
        countdownTimer = nil
        samplePollTimer = nil
        if isChecking, let device, !device.usesMuseKit {
            if device.includesFNIRS { MendiManager.shared.stopCollection() }
            if device.includesEEG { EEGManager.shared.stopCollection() }
        } else if isChecking {
            DeviceRuntime.muse.disconnect()
        }
        isChecking = false
    }

    private func pollMendiSamples() {
        let sampleCount = MendiManager.shared.data[0].count
        guard sampleCount - 1 > lastSampleIndex else { return }
        let now = Date.timeIntervalSinceReferenceDate
        for _ in (lastSampleIndex + 1)..<sampleCount {
            sampleTimes.append(now)
        }
        lastSampleIndex = sampleCount - 1
    }

    private func finishMendiCheck() {
        samplePollTimer?.invalidate()
        samplePollTimer = nil
        let device = device ?? .mendiNIRS
        let mendi = MendiManager.shared
        if device.includesFNIRS { mendi.stopCollection() }
        if device.includesEEG { EEGManager.shared.stopCollection() }

        var channels: [(name: String, result: String, passed: Bool)] = []
        var modalityPassed = true
        var lightWarning = false
        var fnirsPassed = false
        if device.includesFNIRS {
            guard let first = sampleTimes.first, let last = sampleTimes.last, last > first else {
                record(SignalCheckResult(
                    passed: false,
                    summary: "No usable fNIRS samples were received. Check the connection and try again.",
                    channels: []
                ))
                isChecking = false
                return
            }

            let rate = Double(sampleTimes.count - 1) / (last - first)
            let corrected = [
                NIRSQualityEstimator.ChannelSamples(channel: .leftLong, wavelength1: mendi.data[0], wavelength2: mendi.data[1]),
                NIRSQualityEstimator.ChannelSamples(channel: .rightLong, wavelength1: mendi.data[2], wavelength2: mendi.data[3]),
                NIRSQualityEstimator.ChannelSamples(channel: .short, wavelength1: mendi.data[4], wavelength2: mendi.data[5]),
            ]
            let raw = [
                NIRSQualityEstimator.ChannelSamples(channel: .leftLong, wavelength1: mendi.rawUncorrected[0], wavelength2: mendi.rawUncorrected[1]),
                NIRSQualityEstimator.ChannelSamples(channel: .rightLong, wavelength1: mendi.rawUncorrected[2], wavelength2: mendi.rawUncorrected[3]),
                NIRSQualityEstimator.ChannelSamples(channel: .short, wavelength1: mendi.rawUncorrected[4], wavelength2: mendi.rawUncorrected[5]),
            ]
            guard let report = NIRSQualityEstimator.evaluate(fs: rate, channels: corrected, ambientChannels: raw) else {
                record(SignalCheckResult(
                    passed: false,
                    summary: "There was not enough fNIRS signal to evaluate sensor contact. Adjust the headset and try again.",
                    channels: []
                ))
                isChecking = false
                return
            }
            if let means = Self.baseline(mendi) {
                mendi.setSessionBaseline(
                    left660: means[0], left805: means[1],
                    right660: means[2], right805: means[3],
                    ss660: means[4], ss805: means[5]
                )
            }
            lightWarning = report.ambient?.isContaminated == true
            fnirsPassed = report.allGood && !lightWarning
            modalityPassed = fnirsPassed
            channels.append(contentsOf: report.channels.map {
                ($0.channel.displayName, String(format: "%.1f dB", $0.cardiacSNRdB), $0.isGood)
            })
        }
        if device.includesEEG {
            if let eegReport = EEGQualityEstimator.evaluate(
                samples: EEGManager.shared.eegdata,
                hasValidFNIRS: fnirsPassed
            ),
               let channel = eegReport.channel {
                channels.append((
                    fnirsPassed ? "EEG channel (fNIRS-supported)" : "EEG channel",
                    String(
                        format: "SD %.0f · range %.0f · artifacts %.0f%% · %@",
                        channel.stdRawUnits,
                        channel.peakToPeakRawUnits,
                        channel.artifactFraction * 100,
                        String(describing: channel.level)
                    ),
                    channel.isGood
                ))
                modalityPassed = modalityPassed && channel.isGood
            } else {
                modalityPassed = false
                channels.append(("EEG channel", "No usable signal", false))
            }
        }
        let summary = lightWarning
            ? "Room-light flicker is affecting the fNIRS signal. Dim the lights and check again."
            : modalityPassed
                ? "\(device.subtitle) signal quality looks good. You can continue."
                : "Reposition the selected headset sensors and check again."
        record(SignalCheckResult(
            passed: modalityPassed,
            summary: summary,
            channels: channels
        ))
        isChecking = false
    }

    private func record(_ result: SignalCheckResult) {
        self.result = result
    }

    private static func museFeedback(
        name: String,
        contacts: [Bool?]
    ) -> (name: String, result: String, passed: Bool) {
        let complete = !contacts.isEmpty && contacts.allSatisfy { $0 != nil }
        let passed = complete && contacts.allSatisfy { $0 == true }
        return (name, complete ? (passed ? "Good contact" : "Adjust this area") : "No usable signal", passed)
    }

    private static func baseline(_ manager: MendiManager) -> [Double]? {
        let values = (0..<6).map { index -> Double? in
            let samples = manager.data[index]
            guard !samples.isEmpty else { return nil }
            return samples.reduce(0, +) / Double(samples.count)
        }
        guard values.allSatisfy({ $0 != nil }) else { return nil }
        return values.compactMap { $0 }
    }
}

@MainActor
final class QuickSessionController: ObservableObject {
    static let duration = 120

    @Published private(set) var isRunning = false
    @Published private(set) var secondsRemaining = duration
    @Published private(set) var errorMessage: String?
    @Published private(set) var taskGLMAnalysis: TaskGLMAnalysis?
    @Published private(set) var taskGLMAnalysisError: String?
    @Published private(set) var savedSessionID: UUID?
    @Published private(set) var startedAt: Date?

    private var timer: Timer?
    private var sessionID = UUID()
    private var participantSessionID: UUID?
    private var device: CaptureDevice?
    private var profileID: UUID?
    private var profileName = ""
    private var qualityPassed = false
    private var qualityWarning = ""
    private var modelContext: ModelContext?
    private var hasFinished = false
    private var museRecordingURL: URL?
    private var cognitiveTask: CognitiveTaskPerformance?
    private var nBackTask: NBackTaskPerformance?
    private var memoryTask: MemoryTaskPerformance?
    private var trailMakingTask: TrailMakingTaskPerformance?

    func start(
        device: CaptureDevice,
        profileID: UUID,
        participantSessionID: UUID,
        profileName: String,
        qualityPassed: Bool,
        qualityWarning: String,
        modelContext: ModelContext,
        duration: Int = 120,
        taskName: String = "quick-session"
    ) {
        guard !isRunning else { return }
        self.device = device
        self.profileID = profileID
        self.participantSessionID = participantSessionID
        self.profileName = profileName
        self.qualityPassed = qualityPassed
        self.qualityWarning = qualityWarning
        self.modelContext = modelContext
        cognitiveTask = nil
        nBackTask = nil
        memoryTask = nil
        trailMakingTask = nil
        self.startedAt = .now
        self.sessionID = UUID()
        self.hasFinished = false
        self.savedSessionID = nil
        self.taskGLMAnalysis = nil
        self.taskGLMAnalysisError = nil
        self.museRecordingURL = nil
        self.secondsRemaining = duration
        self.errorMessage = nil

        if device.usesMuseKit {
            let configuration = MuseTaskConfiguration(
                record: MuseRecordFlags(nirs: device.includesFNIRS, eeg: device.includesEEG, accel: false),
                enableRealtimeProcessing: false,
                enableNeuroFeedback: false,
                expectedEvents: []
            )
            guard let recordingURL = DeviceRuntime.muse.startRecording(
                taskName: "\(taskName)-\(sessionID.uuidString)",
                configuration: configuration
            ) else {
                errorMessage = "MuseKit could not start a recording. Confirm the Muse headset is connected."
                return
            }
            museRecordingURL = recordingURL
            DeviceRuntime.muse.recordEvent(
                label: "quick_session_start",
                type: .startAcquisition
            )
        } else {
            guard (!device.includesFNIRS || MendiManager.shared.isConnected),
                  (!device.includesEEG || EEGManager.shared.isConnected)
            else {
                errorMessage = "A selected recording device is disconnected."
                return
            }
            if device.includesFNIRS { MendiManager.shared.startCollection() }
            if device.includesEEG { EEGManager.shared.startCollection() }
        }

        isRunning = true
        timer?.invalidate()
        if duration > 0 {
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.secondsRemaining -= 1
                    if self.secondsRemaining <= 0 {
                        self.timer?.invalidate()
                        self.timer = nil
                        self.finish()
                    }
                }
            }
        }
    }

    func stopEarly() {
        guard isRunning else { return }
        finish()
    }

    func stopWithCognitiveTask(_ performance: CognitiveTaskPerformance) {
        guard isRunning else { return }
        cognitiveTask = performance
        finish()
    }

    func stopWithNBackTask(_ performance: NBackTaskPerformance) {
        guard isRunning else { return }
        nBackTask = performance
        finish()
    }

    func stopWithMemoryTask(_ performance: MemoryTaskPerformance) {
        guard isRunning else { return }
        memoryTask = performance
        finish()
    }

    func stopWithTrailMakingTask(_ performance: TrailMakingTaskPerformance) {
        guard isRunning else { return }
        trailMakingTask = performance
        finish()
    }

    func stopIfNeeded(cognitiveTask performance: CognitiveTaskPerformance?) {
        if isRunning {
            cognitiveTask = performance
            finish()
        }
    }

    func stopIfNeeded() {
        stopIfNeeded(cognitiveTask: nil)
    }

    private func finish() {
        guard !hasFinished,
              let device,
              let profileID,
              let participantSessionID,
              let modelContext else { return }
        hasFinished = true
        timer?.invalidate()
        timer = nil
        isRunning = false

        let completedAt = Date()
        let actualDuration = startedAt.map { completedAt.timeIntervalSince($0) } ?? 0
        let taskTiming: (phases: [GoNoGoPhaseEvent], startedAt: Date, duration: Double)?
        if let cognitiveTask {
            taskTiming = (cognitiveTask.phases, cognitiveTask.startedAt, cognitiveTask.durationSeconds)
        } else if let nBackTask {
            taskTiming = (nBackTask.phases, nBackTask.startedAt, nBackTask.durationSeconds)
        } else if let memoryTask {
            taskTiming = (memoryTask.phases, memoryTask.startedAt, memoryTask.durationSeconds)
        } else if let trailMakingTask {
            taskTiming = (trailMakingTask.phases, trailMakingTask.startedAt, trailMakingTask.durationSeconds)
        } else {
            taskTiming = nil
        }
        var nirsPath: String?
        var eegPath: String?
        var summaryMetricsJSON: String?
        var summaryError: String?
        do {
            if device.usesMuseKit {
                DeviceRuntime.muse.stopRecording()
                guard let recordingURL = DeviceRuntime.muse.lastRecordingURL ?? museRecordingURL else {
                    throw NSError(
                        domain: "fNIIRSRecording",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "MuseKit did not provide a recording location."]
                    )
                }
                let fileURL = try Self.writeMuseJSON(
                    sourceDirectory: recordingURL,
                    profileID: profileID,
                    participantSessionID: participantSessionID,
                    profileName: profileName,
                    sessionID: sessionID,
                    device: device,
                    startedAt: startedAt ?? completedAt,
                    completedAt: completedAt,
                    duration: actualDuration,
                    qualityPassed: qualityPassed,
                    qualityWarning: qualityWarning,
                    recordingKind: taskTiming == nil ? .quick : .cognitive
                )
                nirsPath = fileURL.path
                if device.includesEEG { eegPath = fileURL.path }
                do {
                    try FileManager.default.removeItem(at: recordingURL)
                } catch {
                    summaryError = "The JSON recording was saved, but temporary Muse CSV files could not be removed: \(error.localizedDescription)"
                }
            } else {
                if device.includesFNIRS { MendiManager.shared.stopCollection() }
                if device.includesEEG { EEGManager.shared.stopCollection() }
                let fileURL = try Self.writeMendiJSON(
                    profileID: profileID,
                    participantSessionID: participantSessionID,
                    profileName: profileName,
                    sessionID: sessionID,
                    device: device,
                    startedAt: startedAt ?? completedAt,
                    completedAt: completedAt,
                    duration: actualDuration,
                    qualityPassed: qualityPassed,
                    qualityWarning: qualityWarning,
                    recordingKind: taskTiming == nil ? .quick : .cognitive
                )
                nirsPath = fileURL.path
                if device.includesEEG { eegPath = fileURL.path }
            }

            var taskGLMAnalysisJSON: String?
            if let nirsPath,
               cognitiveTask != nil || nBackTask != nil || memoryTask != nil || trailMakingTask != nil {
                let recordingURL = URL(fileURLWithPath: nirsPath)
                var recording = try RecordingDataFile.read(from: recordingURL)
                recording.cognitiveTask = cognitiveTask
                recording.nBackTask = nBackTask
                recording.memoryTask = memoryTask
                recording.trailMakingTask = trailMakingTask

                if let taskTiming {
                    do {
                        let analysis = try SessionSummaryAnalyzer.analyzeTask(
                            recording: recording,
                            device: device,
                            phases: taskTiming.phases,
                            recordingStartedAt: startedAt ?? taskTiming.startedAt,
                            taskStartedAt: taskTiming.startedAt,
                            duration: taskTiming.duration
                        )
                        recording.taskGLMAnalysis = analysis
                        taskGLMAnalysis = analysis
                        let encoded = try JSONEncoder().encode(analysis)
                        guard let json = String(data: encoded, encoding: .utf8) else {
                            throw NSError(
                                domain: "fNIIRSRecordIRTaskGLM",
                                code: 1,
                                userInfo: [NSLocalizedDescriptionKey: "The task GLM results could not be encoded."]
                            )
                        }
                        taskGLMAnalysisJSON = json
                    } catch {
                        taskGLMAnalysisError = error.localizedDescription
                        recording.taskGLMAnalysisError = taskGLMAnalysisError
                    }
                }
                try recording.write(to: recordingURL)
            }

            if let nirsPath {
                do {
                    let recordingURL = URL(fileURLWithPath: nirsPath)
                    let metrics: SessionSummaryMetrics
                    if let taskTiming {
                        let recording = try RecordingDataFile.read(from: recordingURL)
                        metrics = try SessionSummaryAnalyzer.analyzeTaskRest(
                            recording: recording,
                            device: device,
                            phases: taskTiming.phases,
                            recordingStartedAt: startedAt ?? taskTiming.startedAt,
                            taskStartedAt: taskTiming.startedAt,
                            duration: taskTiming.duration
                        )
                    } else {
                        metrics = try SessionSummaryAnalyzer.analyze(
                            device: device,
                            nirsURL: recordingURL,
                            eegURL: eegPath.map { URL(fileURLWithPath: $0) },
                            duration: actualDuration
                        )
                    }
                    let encoded = try JSONEncoder().encode(metrics)
                    guard let json = String(data: encoded, encoding: .utf8) else {
                        throw NSError(
                            domain: "fNIIRSRecording",
                            code: 3,
                            userInfo: [NSLocalizedDescriptionKey: "The calculated session summary could not be encoded."]
                        )
                    }
                    summaryMetricsJSON = json
                    var recording = try RecordingDataFile.read(from: recordingURL)
                    recording.summaryMetrics = metrics
                    recording.summaryError = summaryError
                    try recording.write(to: recordingURL)
                } catch {
                    summaryError = [summaryError, error.localizedDescription]
                        .compactMap { $0 }
                        .joined(separator: " ")
                    do {
                        var recording = try RecordingDataFile.read(from: URL(fileURLWithPath: nirsPath))
                        recording.summaryError = summaryError
                        try recording.write(to: URL(fileURLWithPath: nirsPath))
                    } catch {
                        summaryError = (summaryError ?? "")
                            + " The raw JSON recording was saved, but summary status could not be added: \(error.localizedDescription)"
                    }
                }
            }

            let record = RecordingSession(
                id: sessionID,
                profileID: profileID,
                participantSessionID: participantSessionID,
                device: device,
                startedAt: startedAt ?? .now,
                durationSeconds: actualDuration,
                qualityPassed: qualityPassed,
                qualityWarning: qualityWarning,
                recordingKind: taskTiming == nil ? .quick : .cognitive,
                nirsFilePath: device.includesFNIRS ? nirsPath : nil,
                eegFilePath: eegPath,
                summaryMetricsJSON: summaryMetricsJSON,
                summaryError: summaryError,
                cognitiveTaskJSON: try cognitiveTask.map { performance in
                    let encoded = try JSONEncoder().encode(performance)
                    guard let json = String(data: encoded, encoding: .utf8) else {
                        throw NSError(
                            domain: "fNIIRSRecording",
                            code: 8,
                            userInfo: [NSLocalizedDescriptionKey: "The cognitive task results could not be encoded."]
                        )
                    }
                    return json
                },
                nBackTaskJSON: try nBackTask.map { performance in
                    let encoded = try JSONEncoder().encode(performance)
                    guard let json = String(data: encoded, encoding: .utf8) else {
                        throw NSError(
                            domain: "fNIIRSRecording",
                            code: 9,
                            userInfo: [NSLocalizedDescriptionKey: "The N-back task results could not be encoded."]
                        )
                    }
                    return json
                },
                memoryTaskJSON: try memoryTask.map { performance in
                    let encoded = try JSONEncoder().encode(performance)
                    guard let json = String(data: encoded, encoding: .utf8) else {
                        throw NSError(
                            domain: "fNIIRSRecording",
                            code: 10,
                            userInfo: [NSLocalizedDescriptionKey: "The Memory task results could not be encoded."]
                        )
                    }
                    return json
                },
                trailMakingTaskJSON: try trailMakingTask.map { performance in
                    let encoded = try JSONEncoder().encode(performance)
                    guard let json = String(data: encoded, encoding: .utf8) else {
                        throw NSError(
                            domain: "fNIIRSRecording",
                            code: 11,
                            userInfo: [NSLocalizedDescriptionKey: "The Trails task results could not be encoded."]
                        )
                    }
                    return json
                },
                taskGLMAnalysisJSON: taskGLMAnalysisJSON,
                taskGLMAnalysisError: taskGLMAnalysisError
            )
            modelContext.insert(record)
            try modelContext.save()
            savedSessionID = sessionID
        } catch {
            errorMessage = "The recording ended, but saving it failed: \(error.localizedDescription)"
        }
    }

    private static func writeMendiJSON(
        profileID: UUID,
        participantSessionID: UUID,
        profileName: String,
        sessionID: UUID,
        device: CaptureDevice,
        startedAt: Date,
        completedAt: Date,
        duration: TimeInterval,
        qualityPassed: Bool,
        qualityWarning: String,
        recordingKind: RecordingKind
    ) throws -> URL {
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
        let sourceColumns = mendi.rawUncorrected + mendi.ambient + Array(mendi.data.prefix(13))
        let nirs: RecordingSignalData?
        if device.includesFNIRS {
            guard let sampleCount = mendi.data.first?.count, sampleCount > 0 else {
                throw NSError(
                    domain: "fNIIRSRecordIRRecording",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "No fNIRS samples were received."]
                )
            }
            let count = min(sampleCount, sourceColumns.prefix(headers.count).map(\.count).min() ?? 0)
            guard count > 0 else {
                throw NSError(
                    domain: "fNIIRSRecordIRRecording",
                    code: 4,
                    userInfo: [NSLocalizedDescriptionKey: "The fNIRS channels did not contain aligned samples."]
                )
            }
            let sampleRate = 31.2
            nirs = RecordingSignalData(
                sampleRateHz: sampleRate,
                timeSeconds: (0..<count).map { Double($0) / sampleRate },
                columns: Dictionary(uniqueKeysWithValues: zip(headers, sourceColumns).map {
                    ($0.0, Array($0.1.prefix(count)))
                })
            )
        } else {
            nirs = nil
        }
        let eeg: RecordingSignalData?
        if device.includesEEG {
            let values = EEGManager.shared.eegdata
            let eegSampleRate = 250.12
            eeg = values.isEmpty ? nil : RecordingSignalData(
                sampleRateHz: eegSampleRate,
                timeSeconds: (0..<values.count).map { Double($0) / eegSampleRate },
                columns: ["value": values]
            )
        } else {
            eeg = nil
        }
        let recording = RecordingDataFile(
            sessionID: sessionID,
            profileID: profileID,
            participantSessionID: participantSessionID,
            profileName: profileName,
            device: device,
            startedAt: startedAt,
            completedAt: completedAt,
            durationSeconds: duration,
            qualityPassed: qualityPassed,
            qualityWarning: qualityWarning,
            nirs: nirs,
            eeg: eeg,
            recordingKind: recordingKind
        )
        return try saveRecordingFile(
            recording,
            profileID: profileID,
            participantSessionID: participantSessionID,
            scanID: sessionID
        )
    }

    private static func writeMuseJSON(
        sourceDirectory: URL,
        profileID: UUID,
        participantSessionID: UUID,
        profileName: String,
        sessionID: UUID,
        device: CaptureDevice,
        startedAt: Date,
        completedAt: Date,
        duration: TimeInterval,
        qualityPassed: Bool,
        qualityWarning: String,
        recordingKind: RecordingKind
    ) throws -> URL {
        let nirs: RecordingSignalData?
        if device.includesFNIRS {
            let opticsURL = sourceDirectory.appendingPathComponent("optics.csv")
            let optics = try readCSV(at: opticsURL)
            guard let times = optics.columns["time"], !times.isEmpty else {
                throw NSError(
                    domain: "fNIIRSRecordIRRecording",
                    code: 5,
                    userInfo: [NSLocalizedDescriptionKey: "MUSE did not record any timestamped fNIRS samples."]
                )
            }
            var nirsColumns = optics.columns
            nirsColumns.removeValue(forKey: "time")
            nirs = RecordingSignalData(
                sampleRateHz: samplingRate(times),
                timeSeconds: times,
                columns: nirsColumns
            )
        } else {
            nirs = nil
        }

        let eegURL = sourceDirectory.appendingPathComponent("eeg.csv")
        let eeg: RecordingSignalData?
        if FileManager.default.fileExists(atPath: eegURL.path) {
            let table = try readCSV(at: eegURL)
            if let eegTimes = table.columns["time"], !eegTimes.isEmpty {
                var eegColumns = table.columns
                eegColumns.removeValue(forKey: "time")
                eeg = RecordingSignalData(
                    sampleRateHz: samplingRate(eegTimes),
                    timeSeconds: eegTimes,
                    columns: eegColumns
                )
            } else {
                eeg = nil
            }
        } else {
            eeg = nil
        }

        let recording = RecordingDataFile(
            sessionID: sessionID,
            profileID: profileID,
            participantSessionID: participantSessionID,
            profileName: profileName,
            device: device,
            startedAt: startedAt,
            completedAt: completedAt,
            durationSeconds: duration,
            qualityPassed: qualityPassed,
            qualityWarning: qualityWarning,
            nirs: nirs,
            eeg: eeg,
            recordingKind: recordingKind
        )
        return try saveRecordingFile(
            recording,
            profileID: profileID,
            participantSessionID: participantSessionID,
            scanID: sessionID
        )
    }

    private struct ImportedCSV {
        let columns: [String: [Double]]
    }

    private static func readCSV(at url: URL) throws -> ImportedCSV {
        let contents = try String(contentsOf: url, encoding: .utf8)
        let lines = contents.split(whereSeparator: \.isNewline)
        guard let header = lines.first else {
            throw NSError(
                domain: "fNIIRSRecording",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "The device recording CSV is empty."]
            )
        }
        let headers = header.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        let rows = lines.dropFirst().compactMap { line -> [Double]? in
            let cells = line.split(separator: ",", omittingEmptySubsequences: false)
            guard cells.count == headers.count else { return nil }
            let values = cells.compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            return values.count == headers.count ? values : nil
        }
        guard !rows.isEmpty else {
            throw NSError(
                domain: "fNIIRSRecording",
                code: 7,
                userInfo: [NSLocalizedDescriptionKey: "The device recording CSV contains no usable data rows."]
            )
        }
        var columns = [String: [Double]]()
        for (index, name) in headers.enumerated() {
            columns[name] = rows.map { $0[index] }
        }
        return ImportedCSV(columns: columns)
    }

    private static func samplingRate(_ times: [Double]) -> Double {
        guard let first = times.first, let last = times.last, last > first else { return 0 }
        return Double(times.count - 1) / (last - first)
    }

    private static func saveRecordingFile(
        _ recording: RecordingDataFile,
        profileID: UUID,
        participantSessionID: UUID,
        scanID: UUID
    ) throws -> URL {
        let root = try FileManager.default.url(
            for: .documentDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = root
            .appendingPathComponent("fNIIRSRecordings", isDirectory: true)
            .appendingPathComponent(profileID.uuidString, isDirectory: true)
            .appendingPathComponent(participantSessionID.uuidString, isDirectory: true)
            .appendingPathComponent(scanID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("session.json")
        try recording.write(to: url)
        return url
    }
}
