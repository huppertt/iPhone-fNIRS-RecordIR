import Foundation
import MuseKit
import MendiSereniBrainKit

struct SessionSummaryMetrics: Codable {
    static let currentSchemaVersion = 5

    let schemaVersion: Int
    let heartRateBPM: Double?
    let hrvRMSSDMilliseconds: Double?
    let bloodOxygenSaturationPercent: Double?
    let tissueOxygenSaturationPercent: Double?
    let cerebralBloodFlowAU: Double?
    let hbo2Micromolar: Double?
    let hbrMicromolar: Double?
    let alphaToDeltaRatio: Double?
    let betaToDeltaRatio: Double?
    let eegArtifactFraction: Double?
    let opticalCalibration: ProvisionalOpticalCalibration?

    init(
        heartRateBPM: Double? = nil,
        hrvRMSSDMilliseconds: Double? = nil,
        bloodOxygenSaturationPercent: Double? = nil,
        tissueOxygenSaturationPercent: Double? = nil,
        cerebralBloodFlowAU: Double? = nil,
        hbo2Micromolar: Double? = nil,
        hbrMicromolar: Double? = nil,
        alphaToDeltaRatio: Double? = nil,
        betaToDeltaRatio: Double? = nil,
        eegArtifactFraction: Double? = nil,
        opticalCalibration: ProvisionalOpticalCalibration? = nil
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.heartRateBPM = heartRateBPM
        self.hrvRMSSDMilliseconds = hrvRMSSDMilliseconds
        self.bloodOxygenSaturationPercent = bloodOxygenSaturationPercent
        self.tissueOxygenSaturationPercent = tissueOxygenSaturationPercent
        self.cerebralBloodFlowAU = cerebralBloodFlowAU
        self.hbo2Micromolar = hbo2Micromolar
        self.hbrMicromolar = hbrMicromolar
        self.alphaToDeltaRatio = alphaToDeltaRatio
        self.betaToDeltaRatio = betaToDeltaRatio
        self.eegArtifactFraction = eegArtifactFraction
        self.opticalCalibration = opticalCalibration
    }

    /// Matches the mean and sample variance of 20 thirty-second windows per device.
    /// The offset changes the arbitrary zero and percentage changes, not raw perfusion.
    static let museFlowScale = 1_444_926.1583620273
    static let museFlowOffset = 2.8257983396220046

    static func normalizedMuseFlow(_ rawFlow: Double) -> Double {
        rawFlow * museFlowScale + museFlowOffset
    }

    static func flowOnOriginalMuseDisplayScale(_ normalizedFlow: Double) -> Double {
        (normalizedFlow - museFlowOffset) / (museFlowScale / 1_000_000)
    }

    func usingCurrentFlowScale(for device: CaptureDevice) -> SessionSummaryMetrics {
        guard schemaVersion < Self.currentSchemaVersion, device.usesMuseKit else { return self }
        let previousScale: Double
        switch schemaVersion {
        case 1: previousScale = 1
        case 2: previousScale = 10_000_000
        case 3: previousScale = 1_000_000
        case 4: previousScale = 4_097_120.1730943574
        default: return self
        }
        return SessionSummaryMetrics(
            heartRateBPM: heartRateBPM, hrvRMSSDMilliseconds: hrvRMSSDMilliseconds,
            bloodOxygenSaturationPercent: bloodOxygenSaturationPercent,
            tissueOxygenSaturationPercent: tissueOxygenSaturationPercent,
            cerebralBloodFlowAU: cerebralBloodFlowAU.map { Self.normalizedMuseFlow($0 / previousScale) },
            hbo2Micromolar: hbo2Micromolar, hbrMicromolar: hbrMicromolar,
            alphaToDeltaRatio: alphaToDeltaRatio, betaToDeltaRatio: betaToDeltaRatio,
            eegArtifactFraction: eegArtifactFraction, opticalCalibration: opticalCalibration
        )
    }

    var alphaBetaRatio: Double? {
        guard let alphaToDeltaRatio, let betaToDeltaRatio,
              alphaToDeltaRatio.isFinite, betaToDeltaRatio.isFinite, betaToDeltaRatio > 0
        else { return nil }
        return alphaToDeltaRatio / betaToDeltaRatio
    }
}

struct ProvisionalOpticalCalibration: Codable {
    let scatteringByWavelength: [String: Double]
    let calibratedAt: Date
    let assumedHbO2Micromolar: Double
    let assumedHbRMicromolar: Double
    var identifier: String? = nil

    func scattering(for wavelength: Int) -> Double? {
        scatteringByWavelength[String(wavelength)]
    }
}

enum SessionSummaryAnalyzer {
    private static let mendiSampleRate = 31.2
    private static let sereniBrainSampleRate = 250.12
    private static let museEEGSampleRate = 256.0
    private static let shortDistanceCentimeters = 1.0
    private static let longDistanceCentimeters = 3.0
    private static let calibrationHbO2Micromolar = 42.0
    private static let calibrationHbRMicromolar = 18.0

    private struct ChannelSignals {
        let hbo2: [Double]
        let hbr: [Double]
    }

    private struct OpticalDataset {
        let intensity: [String: [Double]]

        var wavelengths: [Int] {
            Set(intensity.keys.compactMap { Int($0.split(separator: "_").last ?? "") }).sorted()
        }

        func values(distance: String, side: String, wavelength: Int) -> [Double]? {
            intensity["\(distance)_\(side)_\(wavelength)"]
        }
    }

    private struct EEGSignals {
        let channels: [[Double]]
        let qualityChannels: [[Double]]
        let sampleRate: Double
        let usesMicrovolts: Bool
    }

    private struct CardiacEstimate {
        let heartRate: Double
        let hrvRMSSD: Double
        let flow: Double
        let weight: Double
    }

    private struct EEGEstimate {
        let alphaToDelta: Double?
        let betaToDelta: Double?
        let artifactFraction: Double
    }

    static func analyze(
        device: CaptureDevice,
        nirsURL: URL,
        eegURL: URL?,
        duration: TimeInterval
    ) throws -> SessionSummaryMetrics {
        let isJSONFile = nirsURL.pathExtension.lowercased() == "json"
        let nirsTable: CSVTable?
        let eegTable: CSVTable?
        if isJSONFile {
            let recording = try RecordingDataFile.read(from: nirsURL)
            if device.includesFNIRS, let nirs = recording.nirs {
                nirsTable = Self.table(from: nirs)
            } else {
                nirsTable = nil
            }
            if device.includesEEG, let eegURL, eegURL.pathExtension.lowercased() != "json" {
                eegTable = try CSVTable.read(from: eegURL, modality: .eeg)
            } else {
                if device.includesEEG, let eeg = recording.eeg {
                    eegTable = Self.table(from: eeg)
                } else {
                    eegTable = nil
                }
            }
        } else {
            if device.includesFNIRS {
                let nirsFileURL = device.usesMuseKit
                    ? nirsURL.appendingPathComponent("optics.csv")
                    : nirsURL
                nirsTable = try CSVTable.read(from: nirsFileURL)
            } else {
                nirsTable = nil
            }
            if device.includesEEG, let eegURL {
                let url = device.usesMuseKit && eegURL.pathExtension.lowercased() != "json"
                    ? eegURL.appendingPathComponent("eeg.csv")
                    : eegURL
                eegTable = FileManager.default.fileExists(atPath: url.path)
                    ? try CSVTable.read(from: url, modality: .eeg)
                    : nil
            } else {
                eegTable = nil
            }
        }
        return try analyze(device: device, nirsTable: nirsTable, eegTable: eegTable, duration: duration)
    }

    static func analyzeTask(
        recording: RecordingDataFile,
        device: CaptureDevice,
        phases: [GoNoGoPhaseEvent],
        recordingStartedAt: Date,
        taskStartedAt: Date,
        duration: TimeInterval
    ) throws -> TaskGLMAnalysis {
        let recordingStartOffset = taskStartedAt.timeIntervalSince(recordingStartedAt)
        var fnirsSignals: [TaskGLMSignalSeries] = []
        var shortSignals: [TaskGLMSignalSeries] = []
        var eegSignals: [TaskGLMSignalSeries] = []

        if device.includesFNIRS {
            guard let recordingNIRS = recording.nirs else {
                throw AnalysisError.invalidRecording("The selected task recorded no fNIRS samples.")
            }
            let table = Self.table(from: recordingNIRS)
            let times = Self.timesRelativeToRecording(
                recordingNIRS.timeSeconds,
                recordingStart: recordingStartedAt
            )
            if device.usesMuseKit {
                let calibration = MuseFNIRSCalibrationEstimator.evaluate(
                    times: recordingNIRS.timeSeconds,
                    columns: table.columns.mapValues { $0.map(Float.init) }
                )
                guard let calibration else {
                    throw AnalysisError.invalidRecording("MUSE optics could not be converted into task hemoglobin time-courses.")
                }
                for channel in [MuseFNIRSChannel.leftLong, .rightLong, .leftShort, .rightShort] {
                    guard let channelCalibration = calibration.channels[channel] else { continue }
                    let hbo2 = Self.convertedHemoglobin(
                        channelCalibration: channelCalibration,
                        columns: table.columns,
                        useHbo2: true
                    )
                    let hbr = Self.convertedHemoglobin(
                        channelCalibration: channelCalibration,
                        columns: table.columns,
                        useHbo2: false
                    )
                    guard hbo2.count == times.count, hbr.count == times.count else { continue }
                    let isShort = channel.isShort
                    let region = channel.isLeft ? "left" : "right"
                    let label = "\(region.capitalized) \(isShort ? "short" : "long")"
                    let hboSignal = TaskGLMSignalSeries(
                        channel: label,
                        region: region,
                        measure: "HbO2",
                        times: times,
                        values: hbo2,
                        sampleRateHz: recordingNIRS.sampleRateHz
                    )
                    let hbrSignal = TaskGLMSignalSeries(
                        channel: label,
                        region: region,
                        measure: "HbR",
                        times: times,
                        values: hbr,
                        sampleRateHz: recordingNIRS.sampleRateHz
                    )
                    if isShort {
                        shortSignals.append(hboSignal)
                        shortSignals.append(hbrSignal)
                    } else {
                        fnirsSignals.append(hboSignal)
                        fnirsSignals.append(hbrSignal)
                    }
                }
            } else {
                for region in ["left", "right"] {
                    let channel = "\(region.capitalized) long"
                    for measure in ["HbO2", "HbR"] {
                        let column = "\(measure == "HbO2" ? "hbo" : "hbr")_\(region)"
                        if let values = table.columns[column], values.count == times.count {
                            fnirsSignals.append(
                                TaskGLMSignalSeries(
                                    channel: channel,
                                    region: region,
                                    measure: measure,
                                    times: times,
                                    values: values,
                                    sampleRateHz: recordingNIRS.sampleRateHz
                                )
                            )
                        }
                    }
                }
                for measure in ["HbO2", "HbR"] {
                    let column = measure == "HbO2" ? "hbo_short" : "hbr_short"
                    if let values = table.columns[column], values.count == times.count {
                        shortSignals.append(
                            TaskGLMSignalSeries(
                                channel: "Short",
                                region: "both",
                                measure: measure,
                                times: times,
                                values: values,
                                sampleRateHz: recordingNIRS.sampleRateHz
                            )
                        )
                    }
                }
            }
        }

        if device.includesEEG {
            guard let recordingEEG = recording.eeg else {
                throw AnalysisError.invalidRecording("The selected task recorded no EEG samples.")
            }
            let table = Self.table(from: recordingEEG)
            let times = Self.timesRelativeToRecording(
                recordingEEG.timeSeconds,
                recordingStart: recordingStartedAt
            )
            if device.usesMuseKit {
                for channel in ["AF7", "AF8", "TP9", "TP10"] {
                    let column = "EEG_\(channel)"
                    guard let values = table.columns[column], values.count == times.count else { continue }
                    eegSignals.append(
                        TaskGLMSignalSeries(
                            channel: channel,
                            region: channel.hasSuffix("7") || channel == "TP9" ? "left" : "right",
                            measure: "rawMuse",
                            times: times,
                            values: values,
                            sampleRateHz: recordingEEG.sampleRateHz
                        )
                    )
                }
            } else if let values = table.columns["value"], values.count == times.count {
                eegSignals.append(
                    TaskGLMSignalSeries(
                        channel: "EEG (forehead)",
                        region: "forehead",
                        measure: "rawSereniBrain",
                        times: times,
                        values: values,
                        sampleRateHz: recordingEEG.sampleRateHz
                    )
                )
            }
        }

        return try TaskGLMAnalyzer.analyze(
            device: device,
            phases: phases,
            recordingStartOffset: recordingStartOffset,
            duration: duration,
            fnirsSignals: fnirsSignals,
            shortSignals: shortSignals,
            eegSignals: eegSignals
        )
    }

    static func analyzeTaskRest(
        recording: RecordingDataFile,
        device: CaptureDevice,
        phases: [GoNoGoPhaseEvent],
        recordingStartedAt: Date,
        taskStartedAt: Date,
        duration: TimeInterval
    ) throws -> SessionSummaryMetrics {
        let restIntervals = phases
            .filter { $0.phase.caseInsensitiveCompare("rest") == .orderedSame && $0.durationSeconds > 0 }
            .map { ($0.startSeconds, $0.startSeconds + $0.durationSeconds) }
        guard !restIntervals.isEmpty else {
            throw AnalysisError.invalidRecording("The cognitive task did not contain any recorded baseline/rest periods.")
        }

        let recordingStartOffset = taskStartedAt.timeIntervalSince(recordingStartedAt)
        func restTable(from signal: RecordingSignalData?) throws -> CSVTable? {
            guard let signal else { return nil }
            guard signal.sampleRateHz.isFinite, signal.sampleRateHz > 0,
                  signal.timeSeconds.allSatisfy(\.isFinite),
                  signal.columns.values.allSatisfy({ $0.count == signal.timeSeconds.count })
            else {
                throw AnalysisError.invalidRecording("The recorded samples could not be aligned to the task rest periods.")
            }

            let taskTimes = Self.timesRelativeToRecording(
                signal.timeSeconds,
                recordingStart: recordingStartedAt
            )
            let indices = taskTimes.indices.filter { index in
                let taskTime = taskTimes[index] - recordingStartOffset
                guard taskTime >= 0, taskTime <= duration else { return false }
                return restIntervals.contains { taskTime >= $0.0 && taskTime < $0.1 }
            }
            guard !indices.isEmpty else { return nil }

            var columns = signal.columns.mapValues { values in
                indices.map { values[$0] }
            }
            columns["time"] = indices.indices.map { Double($0) / signal.sampleRateHz }
            return CSVTable(columns: columns)
        }

        let nirsTable = try device.includesFNIRS ? restTable(from: recording.nirs) : nil
        let eegTable = try device.includesEEG ? restTable(from: recording.eeg) : nil
        let restDuration = restIntervals.reduce(0.0) { total, interval in
            total + interval.1 - interval.0
        }
        guard restDuration > 0 else {
            throw AnalysisError.invalidRecording("No samples overlapped the cognitive task baseline/rest periods.")
        }

        return try analyze(
            device: device,
            nirsTable: nirsTable,
            eegTable: eegTable,
            duration: restDuration
        )
    }

    private static func timesRelativeToRecording(_ times: [Double], recordingStart: Date) -> [Double] {
        guard times.first.map({ $0 > 1_000_000 }) == true else { return times }
        let epoch = recordingStart.timeIntervalSince1970
        return times.map { $0 - epoch }
    }

    static func analyzeLive(
        device: CaptureDevice,
        nirsColumns: [String: [Double]]?,
        eegColumns: [String: [Double]]?,
        duration: TimeInterval
    ) throws -> SessionSummaryMetrics {
        let nirsTable: CSVTable?
        if let nirsColumns {
            nirsTable = CSVTable(columns: nirsColumns)
        } else {
            nirsTable = nil
        }
        let eegTable: CSVTable?
        if let eegColumns {
            eegTable = CSVTable(columns: eegColumns)
        } else {
            eegTable = nil
        }
        return try analyze(device: device, nirsTable: nirsTable, eegTable: eegTable, duration: duration)
    }

    /// Uses the same pulse-flow estimator as scan summaries, independently for each long channel.
    /// Missing regional data is not replaced with the whole-head average.
    static func liveRegionalFlow(
        device: CaptureDevice,
        columns: [String: [Double]],
        duration: TimeInterval
    ) throws -> (left: Double?, right: Double?) {
        let table = CSVTable(columns: columns)
        if device.usesMuseKit {
            guard let times = columns["time"],
                  let calibration = MuseFNIRSCalibrationEstimator.evaluate(
                    times: times, columns: columns.mapValues { $0.map(Float.init) }
                  ),
                  let first = times.first, let last = times.last, last > first
            else { return (nil, nil) }
            let rate = Double(times.count - 1) / (last - first)
            func flow(_ channel: MuseFNIRSChannel) -> Double? {
                guard let coefficients = calibration.channels[channel] else { return nil }
                return estimateCardiac(
                    from: ChannelSignals(
                        hbo2: convertedHemoglobin(channelCalibration: coefficients, columns: columns, useHbo2: true),
                        hbr: convertedHemoglobin(channelCalibration: coefficients, columns: columns, useHbo2: false)
                    ),
                    sampleRate: rate
                ).map { SessionSummaryMetrics.normalizedMuseFlow($0.flow) }
            }
            return (flow(.leftLong), flow(.rightLong))
        }
        let dataset = try mendiSignals(from: table, duration: duration)
        return (
            estimateCardiac(from: dataset.signals[0], sampleRate: dataset.sampleRate)?.flow,
            estimateCardiac(from: dataset.signals[1], sampleRate: dataset.sampleRate)?.flow
        )
    }

    private static func analyze(
        device: CaptureDevice,
        nirsTable: CSVTable?,
        eegTable: CSVTable?,
        duration: TimeInterval
    ) throws -> SessionSummaryMetrics {
        let signals: [ChannelSignals]
        let sampleRate: Double
        let optical: OpticalDataset

        if device.includesFNIRS {
            guard let nirsTable else {
                throw AnalysisError.invalidRecording("The fNIRS recording is missing.")
            }
            if device.usesMuseKit {
                let museResult = try museSignals(from: nirsTable)
                signals = museResult.signals
                sampleRate = museResult.sampleRate
                optical = museResult.optical
            } else {
                let mendiResult = try mendiSignals(from: nirsTable, duration: duration)
                signals = mendiResult.signals
                sampleRate = mendiResult.sampleRate
                optical = mendiResult.optical
            }
        } else {
            signals = []
            sampleRate = 0
            optical = OpticalDataset(intensity: [:])
        }

        let cardiac = signals.compactMap { estimateCardiac(from: $0, sampleRate: sampleRate) }
        let weights = cardiac.map(\.weight)
        let heartRate = weightedMean(cardiac.map(\.heartRate), weights: weights)
        let hrv = weightedMean(cardiac.map(\.hrvRMSSD), weights: weights)
        let flow = weightedMean(cardiac.map(\.flow), weights: weights).map {
            device.usesMuseKit ? SessionSummaryMetrics.normalizedMuseFlow($0) : $0
        }
        let pulseOxygen = pulseOxygenation(optical, sampleRate: sampleRate, device: device)

        let calibration = device.includesFNIRS ? try OpticalCalibrationStore.load(for: device) : nil
        let absoluteOxygen = calibration.flatMap { estimateAbsoluteOxygen(optical, calibration: $0, device: device) }

        var eegEstimate: EEGEstimate?
        if device.includesEEG {
            guard let eegTable else {
                throw AnalysisError.invalidRecording("The EEG recording is missing.")
            }
            let eeg = try eegSignals(from: eegTable, device: device)
            eegEstimate = estimateEEG(eeg)
        }

        return SessionSummaryMetrics(
            heartRateBPM: heartRate,
            hrvRMSSDMilliseconds: hrv,
            bloodOxygenSaturationPercent: pulseOxygen,
            tissueOxygenSaturationPercent: absoluteOxygen?.saturationPercent,
            cerebralBloodFlowAU: flow,
            hbo2Micromolar: absoluteOxygen?.hbo2Micromolar,
            hbrMicromolar: absoluteOxygen?.hbrMicromolar,
            alphaToDeltaRatio: eegEstimate?.alphaToDelta,
            betaToDeltaRatio: eegEstimate?.betaToDelta,
            eegArtifactFraction: eegEstimate?.artifactFraction,
            opticalCalibration: calibration
        )
    }

    static func calibrateFromHeadRecording(
        device: CaptureDevice,
        nirsURL: URL,
        duration: TimeInterval
    ) throws -> ProvisionalOpticalCalibration {
        guard device.includesFNIRS else {
            throw AnalysisError.calibrationUnavailable("Optical calibration requires fNIRS data.")
        }
        guard duration >= 60 else {
            throw AnalysisError.calibrationUnavailable(
                "Use a recording of at least 60 seconds for provisional optical calibration."
            )
        }
        let url = device.usesMuseKit && nirsURL.pathExtension.lowercased() != "json"
            ? nirsURL.appendingPathComponent("optics.csv")
            : nirsURL
        let table = try CSVTable.read(from: url)
        let optical = device.usesMuseKit
            ? museOpticalDataset(from: table)
            : mendiOpticalDataset(from: table)
        let coefficients = extinctionCoefficients(for: device)
        var scattering: [String: Double] = [:]

        for wavelength in optical.wavelengths {
            guard let extinction = coefficients[wavelength] else { continue }
            let targetAbsorption = calibrationHbO2Micromolar * 1e-6 * extinction.hbo2
                + calibrationHbRMicromolar * 1e-6 * extinction.hbr
            guard let slope = opticalSlope(optical, wavelength: wavelength), slope > 0 else { continue }

            // The common voltage-to-intensity scale cancels in the short/long ratio.
            let value = 1.0 / (3.0 * slope) - targetAbsorption
            if value.isFinite, value > 0 {
                scattering[String(wavelength)] = value
            }
        }

        let requiredWavelengths = device.usesMuseKit ? ["730", "850"] : ["660", "805"]
        guard requiredWavelengths.allSatisfy({ scattering[$0] != nil }) else {
            throw AnalysisError.calibrationUnavailable(
                "The saved recording did not contain valid short- and long-distance intensities at both required wavelengths for calibration."
            )
        }

        let calibration = ProvisionalOpticalCalibration(
            scatteringByWavelength: scattering,
            calibratedAt: .now,
            assumedHbO2Micromolar: calibrationHbO2Micromolar,
            assumedHbRMicromolar: calibrationHbRMicromolar,
            identifier: "manual-\(UUID().uuidString)"
        )
        try OpticalCalibrationStore.save(calibration, for: device)
        return calibration
    }

    static func recalibrateAndAnalyze(
        device: CaptureDevice,
        nirsURL: URL,
        eegURL: URL?,
        duration: TimeInterval
    ) throws -> SessionSummaryMetrics {
        _ = try calibrateFromHeadRecording(device: device, nirsURL: nirsURL, duration: duration)
        return try analyze(device: device, nirsURL: nirsURL, eegURL: eegURL, duration: duration)
    }

    private static func table(from signal: RecordingSignalData) -> CSVTable {
        var columns = signal.columns
        columns["time"] = signal.timeSeconds
        return CSVTable(columns: columns)
    }

    private static func mendiSignals(
        from table: CSVTable,
        duration: TimeInterval
    ) throws -> (signals: [ChannelSignals], sampleRate: Double, optical: OpticalDataset) {
        guard table.rows.count >= 8 else {
            throw AnalysisError.invalidRecording("The Mendi NIRS file contains too few samples.")
        }
        guard duration > 0 else {
            throw AnalysisError.invalidRecording("The Mendi recording duration is invalid.")
        }
        let sampleRate = mendiSampleRate
        let columns = table.columns
        func required(_ name: String) throws -> [Double] {
            guard let values = columns[name] else {
                throw AnalysisError.invalidRecording("The Mendi recording is missing the \(name) column.")
            }
            return values
        }
        let signals = [
            ChannelSignals(hbo2: try required("hbo_left"), hbr: try required("hbr_left")),
            ChannelSignals(hbo2: try required("hbo_right"), hbr: try required("hbr_right")),
            ChannelSignals(hbo2: try required("hbo_short"), hbr: try required("hbr_short")),
        ]
        return (signals, sampleRate, mendiOpticalDataset(from: table))
    }

    private static func museSignals(
        from table: CSVTable
    ) throws -> (signals: [ChannelSignals], sampleRate: Double, optical: OpticalDataset) {
        guard let times = table.columns["time"], times.count >= 16,
              let first = times.first, let last = times.last, last > first
        else {
            throw AnalysisError.invalidRecording("The Muse optics file contains too few timestamped samples.")
        }
        let sampleRate = Double(times.count - 1) / (last - first)
        guard sampleRate >= 8, sampleRate.isFinite else {
            throw AnalysisError.invalidRecording("The Muse optics sampling rate is invalid.")
        }
        let columns = table.columns.mapValues { $0.map(Float.init) }
        guard let calibration = MuseFNIRSCalibrationEstimator.evaluate(times: times, columns: columns) else {
            throw AnalysisError.invalidRecording("Muse optics could not be converted to hemoglobin; check signal quality and retry.")
        }

        var signals: [ChannelSignals] = []
        for channel in [MuseFNIRSChannel.leftLong, .rightLong, .leftShort, .rightShort] {
            guard let channelCalibration = calibration.channels[channel] else { continue }
            let hbo = convertedHemoglobin(
                channelCalibration: channelCalibration,
                columns: table.columns,
                useHbo2: true
            )
            let hbr = convertedHemoglobin(
                channelCalibration: channelCalibration,
                columns: table.columns,
                useHbo2: false
            )
            if hbo.count >= 16, hbo.count == hbr.count {
                signals.append(ChannelSignals(hbo2: hbo, hbr: hbr))
            }
        }
        guard !signals.isEmpty else {
            throw AnalysisError.invalidRecording("Muse did not provide any usable fNIRS channels.")
        }
        return (signals, sampleRate, museOpticalDataset(from: table))
    }

    private static func convertedHemoglobin(
        channelCalibration: MuseFNIRSChannelCalibration,
        columns: [String: [Double]],
        useHbo2: Bool
    ) -> [Double] {
        guard let firstLabel = channelCalibration.columnLabels.first,
              let firstColumn = columns[firstLabel]
        else { return [] }
        let count = channelCalibration.columnLabels.compactMap { columns[$0]?.count }.min() ?? 0
        guard count == firstColumn.count else { return [] }
        let coefficients = useHbo2
            ? channelCalibration.hbo2Coefficients
            : channelCalibration.hbrCoefficients
        guard coefficients.count == channelCalibration.columnLabels.count,
              channelCalibration.baselineIntensity.count == coefficients.count
        else { return [] }

        return (0..<count).map { index in
            channelCalibration.columnLabels.indices.reduce(0.0) { total, wavelengthIndex in
                let label = channelCalibration.columnLabels[wavelengthIndex]
                let baseline = channelCalibration.baselineIntensity[wavelengthIndex]
                guard let values = columns[label], values[index] > 0, baseline > 0 else { return total }
                let opticalDensity = -log10(values[index] / baseline)
                return total + coefficients[wavelengthIndex] * opticalDensity
            }
        }
    }

    private static func mendiOpticalDataset(from table: CSVTable) -> OpticalDataset {
        let columns = table.columns
        let ambientShort = columns["ambient_short"] ?? []
        var intensity: [String: [Double]] = [:]
        for side in ["left", "right"] {
            guard let ambientLong = columns["ambient_\(side)"] else { continue }
            for wavelength in [660, 805] {
                let tag = String(wavelength)
                guard let longRaw = columns["uncorrected_\(tag)_\(side)"],
                      let shortRaw = columns["uncorrected_\(tag)_short"]
                else { continue }
                intensity["long_\(side)_\(wavelength)"] = zip(longRaw, ambientLong).map {
                    max($0 - $1, 1)
                }
                intensity["short_\(side)_\(wavelength)"] = zip(shortRaw, ambientShort).map {
                    max($0 - $1, 1)
                }
            }
        }
        return OpticalDataset(intensity: intensity)
    }

    private static func museOpticalDataset(from table: CSVTable) -> OpticalDataset {
        var intensity: [String: [Double]] = [:]
        for (channel, position) in [
            ("SHORT_LEFT", "short_left"),
            ("SHORT_RIGHT", "short_right"),
            ("LONG_LEFT", "long_left"),
            ("LONG_RIGHT", "long_right"),
        ] {
            for wavelength in [660, 730, 850] {
                // The Muse red channel is not reliable at long separation.
                if position.hasPrefix("long_"), wavelength == 660 {
                    continue
                }
                let label = "OPTICS_\(channel)_\(wavelength)"
                if let values = table.columns[label] {
                    intensity["\(position)_\(wavelength)"] = values
                }
            }
        }
        return OpticalDataset(intensity: intensity)
    }

    private static func eegSignals(
        from table: CSVTable,
        device: CaptureDevice
    ) throws -> EEGSignals {
        if device.usesMuseKit {
            let channels = ["EEG_AF7", "EEG_AF8", "EEG_TP9", "EEG_TP10"].compactMap { table.columns[$0] }
            guard !channels.isEmpty else {
                throw AnalysisError.invalidRecording("The Muse EEG file contains no recognized EEG electrodes.")
            }
            return EEGSignals(
                channels: channels.map {
                    EEGSignalFilter.process(
                        $0,
                        sampleRateHz: museEEGSampleRate,
                        outlierDeviationFloor: 100
                    )
                },
                qualityChannels: channels,
                sampleRate: museEEGSampleRate,
                usesMicrovolts: true
            )
        }

        guard let values = table.columns["value"], values.count >= 256 else {
            throw AnalysisError.invalidRecording("The SereniBrain EEG file contains too few samples.")
        }
        return EEGSignals(
            channels: [EEGSignalFilter.process(values, sampleRateHz: sereniBrainSampleRate)],
            qualityChannels: [values],
            sampleRate: sereniBrainSampleRate,
            usesMicrovolts: false
        )
    }

    private static func estimateCardiac(from signals: ChannelSignals, sampleRate: Double) -> CardiacEstimate? {
        let count = min(signals.hbo2.count, signals.hbr.count)
        guard count >= Int(sampleRate * 8), sampleRate >= 8 else { return nil }
        let hbo = Array(signals.hbo2.prefix(count))
        let hbt = zip(signals.hbo2.prefix(count), signals.hbr.prefix(count)).map { $0.0 + $0.1 }
        let hboFiltered = cardiacBand(hbo, sampleRate: sampleRate)
        let hbtFiltered = cardiacBand(hbt, sampleRate: sampleRate)
        let peaks = pulsePeaks(in: hboFiltered, sampleRate: sampleRate)
        guard peaks.count >= 4 else { return nil }
        let intervals = zip(peaks, peaks.dropFirst()).map {
            Double($0.1 - $0.0) / sampleRate
        }.filter { (0.33...1.7).contains($0) }
        guard intervals.count >= 3 else { return nil }
        let rates = intervals.map { 60.0 / $0 }
        let successiveChanges = zip(intervals, intervals.dropFirst()).map { $0.1 - $0.0 }
        guard let heartRate = median(rates), !successiveChanges.isEmpty else { return nil }
        let rmssd = (successiveChanges.reduce(0) { $0 + $1 * $1 } / Double(successiveChanges.count)).squareRoot() * 1_000
        guard let flow = pulseFlowEstimate(hbtFiltered, sampleRate: sampleRate) else { return nil }

        let signalVariance = variance(hboFiltered)
        let residual = zip(hbo, hboFiltered).map { $0.0 - $0.1 }
        let noiseVariance = variance(residual)
        let snr = signalVariance / max(noiseVariance, 1e-12)
        let weight = min(1, max(0.01, snr / (1 + snr)))
        return CardiacEstimate(heartRate: heartRate, hrvRMSSD: rmssd, flow: flow, weight: weight)
    }

    private static func cardiacBand(_ signal: [Double], sampleRate: Double) -> [Double] {
        let window = max(3, Int((sampleRate * 2.0).rounded()))
        var prefix = [Double](repeating: 0, count: signal.count + 1)
        for index in signal.indices {
            prefix[index + 1] = prefix[index] + signal[index]
        }
        let detrended = signal.indices.map { index -> Double in
            let start = max(0, index - window / 2)
            let end = min(signal.count, index + window / 2 + 1)
            let localMean = (prefix[end] - prefix[start]) / Double(end - start)
            return signal[index] - localMean
        }
        let lowPassAlpha = 1 - exp(-2 * Double.pi * 2.5 / sampleRate)
        var filtered = [Double](repeating: 0, count: detrended.count)
        for index in detrended.indices {
            let previous = index == 0 ? 0 : filtered[index - 1]
            filtered[index] = previous + lowPassAlpha * (detrended[index] - previous)
        }
        return filtered
    }

    private static func pulsePeaks(in signal: [Double], sampleRate: Double) -> [Int] {
        guard signal.count >= 3, let low = percentile(signal, 10), let high = percentile(signal, 90),
              high > low
        else { return [] }
        let threshold = low + (high - low) * 0.35
        let refractory = max(1, Int((sampleRate * 60 / 180).rounded()))
        var peaks: [Int] = []
        for index in 1..<(signal.count - 1)
        where signal[index] >= threshold && signal[index] >= signal[index - 1] && signal[index] > signal[index + 1] {
            if let previous = peaks.last, index - previous < refractory {
                if signal[index] > signal[previous] { peaks[peaks.count - 1] = index }
            } else {
                peaks.append(index)
            }
        }
        return peaks
    }

    private static func pulseFlowEstimate(_ signal: [Double], sampleRate: Double) -> Double? {
        let windowSize = max(3, Int((sampleRate * 3).rounded()))
        var lower = [Double](repeating: 0, count: signal.count)
        var upper = [Double](repeating: 0, count: signal.count)
        for index in signal.indices {
            let start = max(0, index - windowSize / 2)
            let end = min(signal.count, index + windowSize / 2 + 1)
            let window = signal[start..<end]
            lower[index] = window.min() ?? 0
            upper[index] = window.max() ?? 0
        }
        let midpoint = zip(lower, upper).map { ($0.0 + $0.1) / 2 }
        var crossings = [0]
        for index in 0..<(signal.count - 1)
        where signal[index] < midpoint[index] && signal[index + 1] >= midpoint[index + 1] {
            crossings.append(index + 1)
        }
        crossings.append(signal.count - 1)
        guard crossings.count >= 4 else { return nil }

        let slopes = (1..<(crossings.count - 1)).compactMap { index -> Double? in
            let previous = crossings[index - 1]
            let crossing = crossings[index]
            let next = crossings[index + 1]
            guard crossing > previous, next > crossing else { return nil }
            let trough = (previous..<crossing).min(by: { signal[$0] < signal[$1] })
            let peak = (crossing..<next).max(by: { signal[$0] < signal[$1] })
            guard let trough, let peak, peak > trough else { return nil }
            let riseSeconds = Double(peak - trough) / sampleRate
            guard riseSeconds > 0 else { return nil }
            let slope = (signal[peak] - signal[trough]) / riseSeconds
            return slope.isFinite && slope > 0 ? slope : nil
        }
        return median(slopes)
    }

    private static func pulseOxygenation(
        _ optical: OpticalDataset,
        sampleRate: Double,
        device: CaptureDevice
    ) -> Double? {
        let wavelengths = optical.wavelengths
        guard let first = wavelengths.first,
              let second = wavelengths.last,
              first != second,
              let extinction1 = extinctionCoefficients(for: device)[first],
              let extinction2 = extinctionCoefficients(for: device)[second]
        else { return nil }

        let estimates = ["left", "right"].compactMap { side -> Double? in
            guard let signal1 = optical.values(distance: "short", side: side, wavelength: first),
                  let signal2 = optical.values(distance: "short", side: side, wavelength: second),
                  let dc1 = positiveMean(signal1),
                  let dc2 = positiveMean(signal2)
            else { return nil }
            let filtered1 = cardiacBand(signal1, sampleRate: sampleRate)
            let filtered2 = cardiacBand(signal2, sampleRate: sampleRate)
            let ac1 = percentile(filtered1, 95)
                .flatMap { top in percentile(filtered1, 5).map { (top - $0) / 2 } }
            let ac2 = percentile(filtered2, 95)
                .flatMap { top in percentile(filtered2, 5).map { (top - $0) / 2 } }
            guard let ac1, let ac2, ac1 > 0, ac2 > 0 else { return nil }
            let ratio = (ac1 / dc1) / (ac2 / dc2)
            let denominator = ratio * (extinction2.hbo2 - extinction2.hbr)
                + (extinction1.hbr - extinction1.hbo2)
            guard denominator.isFinite, abs(denominator) > 1e-12 else { return nil }
            let saturation = (extinction1.hbr - ratio * extinction2.hbr) / denominator
            guard saturation.isFinite else { return nil }
            return min(100, max(0, saturation * 100))
        }
        return median(estimates)
    }

    private static func estimateAbsoluteOxygen(
        _ optical: OpticalDataset,
        calibration: ProvisionalOpticalCalibration,
        device: CaptureDevice
    ) -> (hbo2Micromolar: Double, hbrMicromolar: Double, saturationPercent: Double)? {
        let coefficients = extinctionCoefficients(for: device)
        let wavelengths = optical.wavelengths.filter {
            calibration.scattering(for: $0) != nil && coefficients[$0] != nil
        }
        guard wavelengths.count >= 2 else { return nil }

        let absorption = wavelengths.compactMap { wavelength -> (Double, Double, Double)? in
            guard let scattering = calibration.scattering(for: wavelength),
                  let extinction = coefficients[wavelength],
                  let slope = opticalSlope(optical, wavelength: wavelength)
            else { return nil }
            guard slope > 0, slope.isFinite else { return nil }
            let mua = 1.0 / (3.0 * slope) - scattering
            return mua.isFinite ? (extinction.hbo2, extinction.hbr, mua) : nil
        }
        guard absorption.count >= 2,
              let concentrations = solveConcentrations(absorption),
              concentrations.hbo2 >= 0, concentrations.hbr >= 0,
              concentrations.hbo2 + concentrations.hbr > 0
        else { return nil }
        let saturation = concentrations.hbo2 / (concentrations.hbo2 + concentrations.hbr)
        return (
            concentrations.hbo2 * 1e6,
            concentrations.hbr * 1e6,
            saturation * 100
        )
    }

    private static func solveConcentrations(
        _ measurements: [(hbo2: Double, hbr: Double, mua: Double)]
    ) -> (hbo2: Double, hbr: Double)? {
        var aa = 0.0, ab = 0.0, bb = 0.0, ay = 0.0, by = 0.0
        for row in measurements {
            aa += row.hbo2 * row.hbo2
            ab += row.hbo2 * row.hbr
            bb += row.hbr * row.hbr
            ay += row.hbo2 * row.mua
            by += row.hbr * row.mua
        }
        let determinant = aa * bb - ab * ab
        guard abs(determinant) > 1e-18 else { return nil }
        return (
            (ay * bb - by * ab) / determinant,
            (by * aa - ay * ab) / determinant
        )
    }

    private static func estimateEEG(_ eeg: EEGSignals) -> EEGEstimate? {
        guard eeg.sampleRate >= 64, !eeg.channels.isEmpty else { return nil }
        let epochSize = Int(eeg.sampleRate.rounded())
        let epochCount = (min(
            eeg.channels.map(\.count).min() ?? 0,
            eeg.qualityChannels.map(\.count).min() ?? 0
        )) / epochSize
        guard epochCount > 0 else { return nil }
        var channelRatios: [(alpha: [Double], beta: [Double])] = eeg.channels.map { _ in ([], []) }
        var acceptedEpochs = 0

        for epoch in 0..<epochCount {
            let start = epoch * epochSize
            let qualitySegments = eeg.qualityChannels.map {
                Array($0[start..<(start + epochSize)])
            }
            guard qualitySegments.allSatisfy({
                isUsableEEGEpoch($0, usesMicrovolts: eeg.usesMicrovolts)
            }) else {
                continue
            }
            acceptedEpochs += 1
            for (channelIndex, channel) in eeg.channels.enumerated() {
                let segment = Array(channel[start..<(start + epochSize)])
                let powers = eegBandPowers(segment, sampleRate: eeg.sampleRate)
                guard powers.delta > 1e-12 else { continue }
                channelRatios[channelIndex].alpha.append(powers.alpha / powers.delta)
                channelRatios[channelIndex].beta.append(powers.beta / powers.delta)
            }
        }
        guard acceptedEpochs * 2 >= epochCount else {
            return EEGEstimate(
                alphaToDelta: nil, betaToDelta: nil,
                artifactFraction: 1 - Double(acceptedEpochs) / Double(epochCount)
            )
        }
        let alpha = channelRatios.compactMap { median($0.alpha) }
        let beta = channelRatios.compactMap { median($0.beta) }
        return EEGEstimate(
            alphaToDelta: median(alpha),
            betaToDelta: median(beta),
            artifactFraction: 1 - Double(acceptedEpochs) / Double(epochCount)
        )
    }

    static func isUsableEEGEpoch(_ values: [Double], usesMicrovolts: Bool) -> Bool {
        guard !values.isEmpty, values.allSatisfy(\.isFinite) else { return false }
        let sorted = values.sorted()
        guard let low = percentile(sorted, 2.5), let high = percentile(sorted, 97.5) else { return false }
        let standardDeviation = sqrt(variance(values))
        let peakToPeak = high - low
        if usesMicrovolts {
            // Muse samples include a DC offset. Reject large AC excursions, not the
            // arbitrary ADC baseline; SD, peak-to-peak, and band power already remove DC.
            let mean = values.reduce(0, +) / Double(values.count)
            return standardDeviation >= 0.2 && standardDeviation < 50
                && peakToPeak >= 1 && peakToPeak < 150
                && (values.map { abs($0 - mean) }.max() ?? .infinity) < 250
        }
        return standardDeviation >= 10 && standardDeviation < 2_000
            && peakToPeak >= 32 && peakToPeak < 10_000
    }

    private static func eegBandPowers(
        _ signal: [Double],
        sampleRate: Double
    ) -> (delta: Double, alpha: Double, beta: Double) {
        let mean = signal.reduce(0, +) / Double(signal.count)
        let tapered = signal.indices.map { index -> Double in
            let window = 0.5 - 0.5 * cos(2 * Double.pi * Double(index) / Double(signal.count - 1))
            return (signal[index] - mean) * window
        }
        var delta = 0.0, alpha = 0.0, beta = 0.0
        for bin in 1...Int(sampleRate / 2) {
            let frequency = Double(bin) * sampleRate / Double(signal.count)
            let power = goertzelPower(tapered, frequency: frequency, sampleRate: sampleRate)
            if (1...4).contains(frequency) { delta += power }
            if (8..<13).contains(frequency) { alpha += power }
            if (13...30).contains(frequency) { beta += power }
        }
        return (delta, alpha, beta)
    }

    private static func goertzelPower(_ signal: [Double], frequency: Double, sampleRate: Double) -> Double {
        let coefficient = 2 * cos(2 * Double.pi * frequency / sampleRate)
        var previous = 0.0
        var previousPrevious = 0.0
        for value in signal {
            let current = value + coefficient * previous - previousPrevious
            previousPrevious = previous
            previous = current
        }
        return max(0, previous * previous + previousPrevious * previousPrevious
            - coefficient * previous * previousPrevious)
    }

    private static func extinctionCoefficients(for device: CaptureDevice) -> [Int: (hbo2: Double, hbr: Double)] {
        if device.usesMuseKit {
            return MuseBeerLambertConstants.extinctionCoefficients.reduce(into: [:]) { result, entry in
                result[Int(entry.key)] = (entry.value.hbo2 * log(10), entry.value.hbr * log(10))
            }
        }

        // These are the effective extinction coefficients implied by the existing Mendi MBLL
        // transform (long-channel path length 2.8 cm x DPF 6). They remain provisional until
        // checked against the device's optical calibration and hemoglobin spectra.
        let hbo = [-7.6605, 33.6893]
        let hbr = [8.7706, -3.3370]
        let determinant = hbo[0] * hbr[1] - hbo[1] * hbr[0]
        guard abs(determinant) > 1e-12 else { return [:] }
        let scale = 1e6 / 16.8
        return [
            660: (hbr[1] / determinant * scale, -hbo[1] / determinant * scale),
            805: (-hbr[0] / determinant * scale, hbo[0] / determinant * scale),
        ]
    }

    private static func opticalSlope(_ optical: OpticalDataset, wavelength: Int) -> Double? {
        let slopes = ["left", "right"].compactMap { side -> Double? in
            guard let short = optical.values(distance: "short", side: side, wavelength: wavelength),
                  let long = optical.values(distance: "long", side: side, wavelength: wavelength),
                  let shortMean = trimmedPositiveMean(short),
                  let longMean = trimmedPositiveMean(long)
            else { return nil }
            let slope = log(shortMean / longMean)
                / (longDistanceCentimeters - shortDistanceCentimeters)
            return slope.isFinite && slope > 0 ? slope : nil
        }
        return median(slopes)
    }

    private static func weightedMean(_ values: [Double], weights: [Double]) -> Double? {
        guard values.count == weights.count, !values.isEmpty else { return nil }
        let weightedTotal = zip(values, weights).reduce(0.0) { $0 + $1.0 * $1.1 }
        let totalWeight = weights.reduce(0, +)
        guard totalWeight > 0 else { return nil }
        let result = weightedTotal / totalWeight
        return result.isFinite ? result : nil
    }

    private static func positiveMean(_ values: [Double]) -> Double? {
        let positive = values.filter { $0.isFinite && $0 > 0 }
        guard !positive.isEmpty else { return nil }
        return positive.reduce(0, +) / Double(positive.count)
    }

    private static func trimmedPositiveMean(_ values: [Double]) -> Double? {
        let positive = values.filter { $0.isFinite && $0 > 0 }.sorted()
        guard !positive.isEmpty else { return nil }
        let retainedCount = positive.count - positive.count / 200
        return positive.prefix(retainedCount).reduce(0, +) / Double(retainedCount)
    }

    private static func variance(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let mean = values.reduce(0, +) / Double(values.count)
        return values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
    }

    private static func percentile(_ values: [Double], _ value: Double) -> Double? {
        let sorted = values.filter(\.isFinite).sorted()
        guard !sorted.isEmpty else { return nil }
        let position = min(1, max(0, value / 100)) * Double(sorted.count - 1)
        let lower = Int(position.rounded(.down))
        let upper = Int(position.rounded(.up))
        guard lower != upper else { return sorted[lower] }
        let fraction = position - Double(lower)
        return sorted[lower] * (1 - fraction) + sorted[upper] * fraction
    }

    private static func median(_ values: [Double]) -> Double? {
        let sorted = values.filter(\.isFinite).sorted()
        guard !sorted.isEmpty else { return nil }
        let midpoint = sorted.count / 2
        return sorted.count.isMultiple(of: 2)
            ? (sorted[midpoint - 1] + sorted[midpoint]) / 2
            : sorted[midpoint]
    }

    private enum AnalysisError: LocalizedError {
        case invalidRecording(String)
        case calibrationUnavailable(String)

        var errorDescription: String? {
            switch self {
            case .invalidRecording(let message), .calibrationUnavailable(let message): message
            }
        }
    }
}

enum OpticalCalibrationStore {
    static func key(for device: CaptureDevice) -> String {
        if device == .mendiSereniBrain {
            return "fNIIRSRecordIR.opticalCalibration.brainRecorder.20261112"
        }
        let family = device.usesMuseKit ? "muse" : "mendi"
        return "fNIIRSRecordIR.opticalCalibration.pairedRest20261104.\(family)"
    }

    private static let previouslySharedMendiKey =
        "fNIIRSRecordIR.opticalCalibration.pairedRest20261104.mendi"

    // The concentration reference is assumed, not measured.
    private static let measuredMendiCalibration = ProvisionalOpticalCalibration(
        scatteringByWavelength: [
            "660": 0.02978205112274307,
            "805": 0.19722386184108887,
        ],
        calibratedAt: Date(timeIntervalSince1970: 1_793_814_425),
        assumedHbO2Micromolar: 42.0,
        assumedHbRMicromolar: 18.0,
        identifier: "paired-rest-20261104-v1-mendi"
    )

    private static let measuredMuseCalibration = ProvisionalOpticalCalibration(
        scatteringByWavelength: [
            "730": 0.22863329278992175,
            "850": 0.2563792583031544,
        ],
        calibratedAt: Date(timeIntervalSince1970: 1_793_813_840),
        assumedHbO2Micromolar: 42.0,
        assumedHbRMicromolar: 18.0,
        identifier: "paired-rest-20261104-v1-muse"
    )

    private static let measuredBrainRecorderCalibration = ProvisionalOpticalCalibration(
        scatteringByWavelength: [
            "660": 0.028784340443536588,
            "805": 0.14227338582376714,
        ],
        calibratedAt: Date(timeIntervalSince1970: 1_794_503_843),
        assumedHbO2Micromolar: 42.0,
        assumedHbRMicromolar: 18.0,
        identifier: "brain-recorder-rest-20261112-v1"
    )

    static func load(for device: CaptureDevice) throws -> ProvisionalOpticalCalibration? {
        guard device.includesFNIRS else { return nil }
        let calibrationKey = key(for: device)
        if let data = UserDefaults.standard.data(forKey: calibrationKey) {
            let calibration = try JSONDecoder().decode(ProvisionalOpticalCalibration.self, from: data)
            try validate(calibration, for: device)
            return calibration
        }

        if device == .mendiSereniBrain,
           let previousCalibration = UserDefaults.standard.data(forKey: previouslySharedMendiKey) {
            let calibration = try JSONDecoder().decode(ProvisionalOpticalCalibration.self, from: previousCalibration)
            try validate(calibration, for: device)
            UserDefaults.standard.set(previousCalibration, forKey: calibrationKey)
            return calibration
        }

        if device.usesMuseKit { return measuredMuseCalibration }
        return device == .mendiSereniBrain ? measuredBrainRecorderCalibration : measuredMendiCalibration
    }

    static func save(_ calibration: ProvisionalOpticalCalibration, for device: CaptureDevice) throws {
        guard device.includesFNIRS else {
            throw RecordingAnalysisError.invalidRecording("Optical calibration requires an fNIRS device.")
        }
        try validate(calibration, for: device)
        let data = try JSONEncoder().encode(calibration)
        UserDefaults.standard.set(data, forKey: key(for: device))
    }

    private static func validate(_ calibration: ProvisionalOpticalCalibration, for device: CaptureDevice) throws {
        let wavelengths = device.usesMuseKit ? [730, 850] : [660, 805]
        guard wavelengths.allSatisfy({ wavelength in
            guard let value = calibration.scattering(for: wavelength) else { return false }
            return value.isFinite && value > 0
        }),
        calibration.assumedHbO2Micromolar.isFinite, calibration.assumedHbO2Micromolar > 0,
        calibration.assumedHbRMicromolar.isFinite, calibration.assumedHbRMicromolar > 0 else {
            throw RecordingAnalysisError.calibrationUnavailable(
                "The optical calibration is invalid or does not match this device's wavelengths."
            )
        }
    }
}

private struct CSVTable {
    let headers: [String]
    let rows: [[Double]]

    init(columns: [String: [Double]]) {
        let resolvedHeaders = columns.keys.sorted()
        headers = resolvedHeaders
        let count = columns.values.map(\.count).min() ?? 0
        rows = (0..<count).map { index in
            resolvedHeaders.map { columns[$0]?[index] ?? .nan }
        }
    }

    enum Modality {
        case nirs
        case eeg
    }

    init(headers: [String], rows: [[Double]]) {
        self.headers = headers
        self.rows = rows
    }

    var columns: [String: [Double]] {
        var result = [String: [Double]]()
        for (index, header) in headers.enumerated() {
            result[header] = rows.compactMap { index < $0.count ? $0[index] : nil }
        }
        return result
    }

    static func read(from url: URL, modality: Modality = .nirs) throws -> CSVTable {
        if url.pathExtension.lowercased() == "json" {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let document = try decoder.decode(
                RecordingDataFile.self,
                from: Data(contentsOf: url)
            )
            let signal: RecordingSignalData
            switch modality {
            case .nirs:
                guard let nirs = document.nirs else {
                    throw RecordingAnalysisError.invalidRecording("The JSON recording contains no fNIRS samples.")
                }
                signal = nirs
            case .eeg:
                guard let eeg = document.eeg else {
                    throw RecordingAnalysisError.invalidRecording("The JSON recording contains no EEG samples.")
                }
                signal = eeg
            }
            var columns = signal.columns
            columns["time"] = signal.timeSeconds
            let headers = columns.keys.sorted()
            let count = columns.values.map(\.count).min() ?? 0
            guard count > 0 else {
                throw RecordingAnalysisError.invalidRecording("The JSON recording contains no sample data.")
            }
            let rows = (0..<count).map { index in
                headers.map { columns[$0]?[index] ?? .nan }
            }
            return CSVTable(headers: headers, rows: rows)
        }

        let contents = try String(contentsOf: url, encoding: .utf8)
        let lines = contents.split(whereSeparator: \.isNewline)
        guard let headerLine = lines.first else {
            throw RecordingAnalysisError.invalidRecording("The recording CSV is empty.")
        }
        let headers = headerLine.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        let rows = lines.dropFirst().compactMap { line -> [Double]? in
            let values = line.split(separator: ",", omittingEmptySubsequences: false)
            guard values.count == headers.count else { return nil }
            let parsed = values.compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            return parsed.count == headers.count ? parsed : nil
        }
        guard !rows.isEmpty else {
            throw RecordingAnalysisError.invalidRecording("The recording CSV has no numeric data rows.")
        }
        return CSVTable(headers: headers, rows: rows)
    }
}

private enum RecordingAnalysisError: LocalizedError {
    case invalidRecording(String)
    case calibrationUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .invalidRecording(let message), .calibrationUnavailable(let message): message
        }
    }
}
