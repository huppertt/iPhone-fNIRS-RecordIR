//
//  MuseRealtimeProcessing.swift
//  MuseKit
//
//  Real-time (during-task) EEG/fNIRS/accelerometer processing pipeline, feeding the app's live
//  neurofeedback plots (`LiveNeuroFeedbackView`). This runs *in addition to* (not instead of)
//  raw-data recording -- `MuseRecordingWriter` always writes the untouched raw samples; this
//  pipeline only produces a filtered/downsampled ~4Hz preview for on-screen plotting.
//
//  EEG: each electrode is bandpass filtered 0.1-50Hz (`MuseStreamingBandpass`) and a short-
//  duration windowed FFT (`MuseFFTBandPowerAnalyzer`) is used to estimate band power (delta,
//  theta, alpha, three beta sub-bands, and total beta) roughly 4 times per second.
//
//  fNIRS: raw amplitude is converted to optical density using the per-channel baseline (I0)
//  measured during the 20s "Check Signals" calibration (`MuseFNIRSCalibrationEstimator`), then
//  lowpass filtered at the ~4Hz output Nyquist and decimated to 4Hz, then converted to HbO2/HbR
//  via a noise-weighted modified Beer-Lambert law -- the same approach as
//  `Example_fNIRS.ipynb`'s `modified_beer_lambert`, but resolved into fixed per-channel linear
//  coefficients from the calibration data so the real-time step is just a dot product (see
//  `MuseFNIRSChannelCalibration`). No short-separation regression is performed (not yet
//  implemented, matching the notebook).
//
//  Accelerometer: each axis is lowpass filtered and decimated to 4Hz the same way as fNIRS.
//

import Foundation

// MARK: - Output sample types

/// Conformed to by every real-time output sample type so buffers can be trimmed generically by
/// age (see `MuseManager`'s `trimRealtimeBuffer`).
public protocol MuseRealtimeTimestamped {
    var time: Double { get }
}

/// The frequency bands the EEG real-time pipeline reports power for (Hz).
public enum MuseEEGBand: String, CaseIterable, Identifiable {
    case delta
    case theta
    case alpha
    case betaLow
    case betaMid
    case betaHigh
    case betaTotal

    public var id: String { rawValue }

    public var range: (fmin: Double, fmax: Double) {
        switch self {
        case .delta: return (0.1, 3)
        case .theta: return (4, 7)
        case .alpha: return (8, 12)
        case .betaLow: return (12, 15)
        case .betaMid: return (16, 20)
        case .betaHigh: return (21, 30)
        case .betaTotal: return (12, 30)
        }
    }

    public var displayName: String {
        switch self {
        case .delta: return "Delta"
        case .theta: return "Theta"
        case .alpha: return "Alpha"
        case .betaLow: return "Beta (low)"
        case .betaMid: return "Beta (mid)"
        case .betaHigh: return "Beta (high)"
        case .betaTotal: return "Beta (total)"
        }
    }
}

/// One EEG band-power output tick (~4Hz): one value per electrode per band.
public struct MuseEEGBandPowerSample: MuseRealtimeTimestamped {
    public let time: Double
    public let power: [MuseEEGElectrode: [MuseEEGBand: Double]]

    public init(time: Double, power: [MuseEEGElectrode: [MuseEEGBand: Double]]) {
        self.time = time
        self.power = power
    }
}

/// One fNIRS hemoglobin output tick (~4Hz): one HbO2/HbR pair per channel, in micromolar.
public struct MuseFNIRSRealtimeSample: MuseRealtimeTimestamped {
    public let time: Double
    public let hbo2: [MuseFNIRSChannel: Double]
    public let hbr: [MuseFNIRSChannel: Double]

    public init(time: Double, hbo2: [MuseFNIRSChannel: Double], hbr: [MuseFNIRSChannel: Double]) {
        self.time = time
        self.hbo2 = hbo2
        self.hbr = hbr
    }
}

/// One downsampled accelerometer output tick (~4Hz), in g.
public struct MuseAccelRealtimeSample: MuseRealtimeTimestamped {
    public let time: Double
    public let x: Double
    public let y: Double
    public let z: Double

    public init(time: Double, x: Double, y: Double, z: Double) {
        self.time = time
        self.x = x
        self.y = y
        self.z = z
    }
}

/// One event design-matrix output tick (~4Hz): one 0/1 regressor value per expected event name
/// (see `MuseTaskConfiguration.expectedEvents`), driven by `MuseRealtimeProcessor.markEventStart`/
/// `markEventEnd`/`markEventDuration` and ticked by `tickEventRegressor(at:)`.
public struct MuseEventRegressorSample: MuseRealtimeTimestamped {
    public let time: Double
    public let values: [String: Double]
}

// MARK: - fNIRS calibration

/// The modified Beer-Lambert law extinction coefficients and path lengths used for the
/// real-time HbO2/HbR conversion. Mirrors `ExtCoef`/`L_long`/`L_short` in `Example_fNIRS.ipynb`
/// exactly -- **keep both definitions in sync**.
public enum MuseBeerLambertConstants {
    /// Specific extinction coefficients (HbO2, HbR), keyed by wavelength (nm). Same values as
    /// the notebook's `ExtCoef` table.
    public static let extinctionCoefficients: [Double: (hbo2: Double, hbr: Double)] = [
        660: (73.5911, 742.9477),
        730: (89.8014, 253.7926),
        850: (243.6151, 159.1833),
    ]
    /// Differential path length factor (already includes source-detector separation), mm.
    public static let pathLengthLong = 35.0 * 6.0
    public static let pathLengthShort = 5.0 * 6.0
}

/// Per-channel fNIRS calibration derived from the 20-second "Check Signals" data: the baseline
/// intensity (I0) used to convert raw amplitude to optical density (`OD = -log10(I / I0)`), and
/// a fixed linear combination of that channel's OD wavelengths that reproduces the noise-
/// weighted modified Beer-Lambert law inversion from `Example_fNIRS.ipynb`'s
/// `modified_beer_lambert` (see `MuseFNIRSCalibrationEstimator` for the derivation).
public struct MuseFNIRSChannelCalibration {
    /// Wavelengths (nm) used for this channel, matching the order of `columnLabels`/
    /// `baselineIntensity`/`hbo2Coefficients`/`hbrCoefficients`. Long channels use [730, 850]
    /// (660nm/red is unusable at that separation); short channels use [660, 730, 850].
    public let wavelengthsNm: [Double]
    /// Raw amplitude column name for each wavelength in `wavelengthsNm`, same order.
    public let columnLabels: [String]
    /// Mean raw amplitude during calibration, per wavelength, same order.
    public let baselineIntensity: [Double]
    /// Fixed noise-weighted linear-combination coefficients (one per wavelength, same order)
    /// that reproduce `modified_beer_lambert`'s HbO2 output: `hbo2(t) = dot(hbo2Coefficients,
    /// dOD(t))`, where `dOD(t)` is `-log10(amplitude(t) / baselineIntensity)` per wavelength.
    public let hbo2Coefficients: [Double]
    /// Same, for HbR.
    public let hbrCoefficients: [Double]
}

/// Full fNIRS calibration: one `MuseFNIRSChannelCalibration` per channel, computed once from the
/// 20-second "Check Signals" recording (see `MuseFNIRSCalibrationEstimator.evaluate`).
public struct MuseFNIRSCalibration {
    public let channels: [MuseFNIRSChannel: MuseFNIRSChannelCalibration]
}

/// Computes `MuseFNIRSCalibration` from the buffered 20-second "Check Signals" optics data.
/// Mirrors `Example_fNIRS.ipynb`'s `modified_beer_lambert` noise-weighting step (each
/// wavelength's contribution is weighted by the inverse of its own high-frequency,
/// non-hemodynamic noise variance) but resolves it once, ahead of time, into fixed per-channel
/// linear coefficients so the real-time pipeline only needs a dot product per output sample.
public enum MuseFNIRSCalibrationEstimator {
    /// High-pass cutoff (Hz) used to isolate non-hemodynamic noise for the per-wavelength
    /// weighting, matching the notebook's `highpass` helper default.
    public static let noiseHighpassHz = 3.0

    public static func evaluate(times: [Double], columns: [String: [Float]]) -> MuseFNIRSCalibration? {
        guard times.count > 1, let firstTime = times.first, let lastTime = times.last, lastTime > firstTime else {
            return nil
        }
        let fs = Double(times.count - 1) / (lastTime - firstTime)
        guard fs.isFinite, fs > 0 else { return nil }

        var channelCalibrations: [MuseFNIRSChannel: MuseFNIRSChannelCalibration] = [:]
        for channel in MuseFNIRSChannel.allCases {
            guard let calibration = calibrate(channel: channel, columns: columns, fs: fs) else { continue }
            channelCalibrations[channel] = calibration
        }

        guard !channelCalibrations.isEmpty else { return nil }
        return MuseFNIRSCalibration(channels: channelCalibrations)
    }

    private static func calibrate(
        channel: MuseFNIRSChannel,
        columns: [String: [Float]],
        fs: Double
    ) -> MuseFNIRSChannelCalibration? {
        let wavelengths = wavelengthsNm(for: channel)
        guard !wavelengths.isEmpty else { return nil }

        var columnLabels: [String] = []
        var baseline: [Double] = []
        var odSeries: [[Double]] = []
        for nm in wavelengths {
            let label = "OPTICS_\(channel.rawValue)_\(wavelengthTag(nm))"
            guard let raw = columns[label], raw.count > 1 else { return nil }
            let values = raw.map(Double.init)
            let mean = values.reduce(0, +) / Double(values.count)
            guard mean > 0 else { return nil }
            columnLabels.append(label)
            baseline.append(mean)
            odSeries.append(values.map { -log10($0 / mean) })
        }

        guard let extRows = extinctionRows(for: wavelengths) else { return nil }
        let pathLength = channel.isShort ? MuseBeerLambertConstants.pathLengthShort : MuseBeerLambertConstants.pathLengthLong

        let noiseVar = odSeries.map { variance(highpassOneShot($0, fs: fs, cutoffHz: noiseHighpassHz)) }
        guard noiseVar.allSatisfy({ $0 > 0 }) else { return nil }
        let weight = noiseVar.map { 1.0 / sqrt($0) }

        let k = wavelengths.count
        // wE (k x 2) = diag(weight) @ extRows * pathLength
        var wE = [[Double]](repeating: [0, 0], count: k)
        for i in 0..<k {
            wE[i][0] = weight[i] * extRows[i].hbo2 * pathLength
            wE[i][1] = weight[i] * extRows[i].hbr * pathLength
        }

        // wE^T wE (2x2)
        var ata = [[Double]](repeating: [0, 0], count: 2)
        for i in 0..<k {
            ata[0][0] += wE[i][0] * wE[i][0]
            ata[0][1] += wE[i][0] * wE[i][1]
            ata[1][0] += wE[i][1] * wE[i][0]
            ata[1][1] += wE[i][1] * wE[i][1]
        }
        guard let ataInv = invert2x2(ata) else { return nil }

        // pinvWE (2 x k) = ataInv @ wE^T
        var pinvWE = [[Double]](repeating: [Double](repeating: 0, count: k), count: 2)
        for row in 0..<2 {
            for col in 0..<k {
                pinvWE[row][col] = ataInv[row][0] * wE[col][0] + ataInv[row][1] * wE[col][1]
            }
        }

        // M (2 x k) = pinvWE @ diag(weight) -- fixed coefficients applied directly to raw dOD.
        var hbo2Coeffs = [Double](repeating: 0, count: k)
        var hbrCoeffs = [Double](repeating: 0, count: k)
        for col in 0..<k {
            hbo2Coeffs[col] = pinvWE[0][col] * weight[col]
            hbrCoeffs[col] = pinvWE[1][col] * weight[col]
        }

        return MuseFNIRSChannelCalibration(
            wavelengthsNm: wavelengths,
            columnLabels: columnLabels,
            baselineIntensity: baseline,
            hbo2Coefficients: hbo2Coeffs,
            hbrCoefficients: hbrCoeffs
        )
    }

    /// Long channels: [730, 850] (660nm/red is unusable at that separation). Short channels: all
    /// three wavelengths -- matching `Example_fNIRS.ipynb`.
    private static func wavelengthsNm(for channel: MuseFNIRSChannel) -> [Double] {
        guard let nmA = MuseOptics16Wavelength.block2Nm, let nmB = MuseOptics16Wavelength.block3Nm else { return [] }
        if channel.isShort, let nmRed = MuseOptics16Wavelength.block0Nm {
            return [nmRed, nmA, nmB].sorted()
        }
        return [nmA, nmB].sorted()
    }

    private static func extinctionRows(for wavelengths: [Double]) -> [(hbo2: Double, hbr: Double)]? {
        var rows: [(hbo2: Double, hbr: Double)] = []
        for nm in wavelengths {
            guard let row = MuseBeerLambertConstants.extinctionCoefficients[nm] else { return nil }
            rows.append(row)
        }
        return rows
    }

    private static func wavelengthTag(_ nm: Double) -> String { String(format: "%.0f", nm) }

    private static func invert2x2(_ m: [[Double]]) -> [[Double]]? {
        let det = m[0][0] * m[1][1] - m[0][1] * m[1][0]
        guard abs(det) > 1e-12 else { return nil }
        let invDet = 1.0 / det
        return [
            [m[1][1] * invDet, -m[0][1] * invDet],
            [-m[1][0] * invDet, m[0][0] * invDet],
        ]
    }

    private static func variance(_ x: [Double]) -> Double {
        guard !x.isEmpty else { return 0 }
        let mean = x.reduce(0, +) / Double(x.count)
        return x.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(x.count)
    }

    /// One-shot forward/backward (zero-phase) highpass, matching the notebook's `highpass`
    /// helper -- used only for the calibration-time noise-variance estimate, not the real-time
    /// stream (which uses causal `MuseStreamingBiquad`s instead).
    private static func highpassOneShot(_ x: [Double], fs: Double, cutoffHz: Double) -> [Double] {
        let forward = MuseStreamingBiquad.highpass(fs: fs, cutoffHz: cutoffHz).apply(to: x)
        let backward = MuseStreamingBiquad.highpass(fs: fs, cutoffHz: cutoffHz).apply(to: Array(forward.reversed()))
        return Array(backward.reversed())
    }
}

// MARK: - Real-time processor

/// Ingests decoded BLE batches during a task recording and produces ~4Hz filtered/downsampled
/// EEG band-power, fNIRS HbO2/HbR, and accelerometer samples for real-time plotting
/// (`LiveNeuroFeedbackView`). Intentionally simple filtering/cleaning -- this is a first
/// real-time pipeline, not a publication-grade one, and does not perform short-separation
/// regression.
///
/// Gated end-to-end by `MuseManager.isRealtimeProcessingEnabled` (mirroring the app's
/// `AppFeatureFlags.enable_realtime_processing`) -- raw data is always written to disk regardless
/// of this flag (see `MuseRecordingWriter`); only this live-preview/plotting path is affected.
public final class MuseRealtimeProcessor {
    /// Output sample rate for all three modalities (fNIRS, EEG band power, accelerometer), and
    /// for the event design matrix (`tickEventRegressor(at:)`).
    public static let outputRateHz = 4.0

    public var onFNIRSSample: ((MuseFNIRSRealtimeSample) -> Void)?
    public var onEEGBandPowerSample: ((MuseEEGBandPowerSample) -> Void)?
    public var onAccelSample: ((MuseAccelRealtimeSample) -> Void)?
    public var onEventRegressorSample: ((MuseEventRegressorSample) -> Void)?

    private var calibration: MuseFNIRSCalibration?

    /// Per-modality processing gates, set from the task's `MuseTaskConfiguration.record` flags
    /// in `reset(calibration:expectedEvents:recordFlags:)`. When a modality is disabled, its
    /// `ingest` handler is skipped entirely (no filtering/FFT work is done, and no samples are
    /// emitted) -- independent of `MuseManager.isRealtimeProcessingEnabled`, which gates this
    /// whole processor at once.
    private var recordFlags: MuseRecordFlags = .allEnabled

    // EEG state.
    private let eegElectrodes: [MuseEEGElectrode] = [.af7, .af8, .tp9, .tp10]
    private let eegBands = MuseEEGBand.allCases
    private let eegNativeFs: Double = MuseSensorConfigTable.sensors[0x11]?.rate ?? 256.0
    private let eegWindowSize = 512 // 2s @ 256Hz, power-of-2 for FFT.
    private var eegFilters: [MuseEEGElectrode: MuseStreamingBandpass] = [:]
    private var eegWindows: [MuseEEGElectrode: [Double]] = [:]
    private var eegAnalyzer: MuseFFTBandPowerAnalyzer
    private let eegHopSize: Int
    private var eegSampleCounter = 0
    private var eegLabelIndex: [String: Int] = [:]

    // fNIRS state.
    private let opticsNativeFs: Double = MuseSensorConfigTable.sensors[0x36]?.rate ?? 64.0
    private let opticsDecimationFactor: Int
    private var opticsSampleCounter = 0
    private var opticsLabelIndex: [String: Int] = [:]
    private var fnirsFilters: [String: MuseStreamingBiquad] = [:] // keyed by raw column label
    private var opticsColumnBaseline: [String: Double] = [:]
    private var fnirsLastFiltered: [String: Double] = [:]

    // Accelerometer state.
    private let accelNativeFs: Double = MuseSensorConfigTable.sensors[0x47]?.rate ?? 52.0
    private let accelDecimationFactor: Int
    private var accelSampleCounter = 0
    private var accelLabelIndex: [String: Int] = [:]
    private var accelFilters: [String: MuseStreamingBiquad] = [:] // "ACC_X"/"ACC_Y"/"ACC_Z"

    // Event design-matrix state. Each expected event name is either "off" (not in
    // `eventState`), holding at 1 indefinitely (`.indefinite`, set by a Block Start until a
    // matching Block End arrives), or holding at 1 until a deadline (`.expiring`, set by a Fixed
    // Duration Event). Names not in `expectedEvents` are ignored here entirely (still logged to
    // `events.tsv` by `MuseCentralManager`, just not part of the design matrix).
    private enum EventRegressorState {
        case indefinite
        case expiring(until: Double)
    }
    private var expectedEvents: [String] = []
    private var eventState: [String: EventRegressorState] = [:]

    public init() {
        eegAnalyzer = MuseFFTBandPowerAnalyzer(windowSize: eegWindowSize, fs: eegNativeFs)
        eegHopSize = max(1, Int((eegNativeFs / Self.outputRateHz).rounded()))
        opticsDecimationFactor = max(1, Int((opticsNativeFs / Self.outputRateHz).rounded()))
        accelDecimationFactor = max(1, Int((accelNativeFs / Self.outputRateHz).rounded()))
    }

    /// Prepares (or re-prepares) the processor for a new recording: resets all filter states/
    /// buffers and installs the given calibration (from the most recent "Check Signals" run),
    /// the task's expected event names (for the event design matrix), and its per-modality
    /// record flags (which modalities' `ingest` processing actually runs).
    public func reset(calibration: MuseFNIRSCalibration?, expectedEvents: [String] = [], recordFlags: MuseRecordFlags = .allEnabled) {
        self.calibration = calibration
        self.recordFlags = recordFlags

        eegFilters = Dictionary(uniqueKeysWithValues: eegElectrodes.map {
            ($0, MuseStreamingBandpass(fs: eegNativeFs, lowCutoffHz: 0.1, highCutoffHz: 50.0))
        })
        eegWindows = Dictionary(uniqueKeysWithValues: eegElectrodes.map { ($0, []) })
        eegSampleCounter = 0
        eegLabelIndex = [:]

        fnirsFilters = [:]
        opticsColumnBaseline = [:]
        fnirsLastFiltered = [:]
        if let calibration {
            for channelCalibration in calibration.channels.values {
                for (index, label) in channelCalibration.columnLabels.enumerated() {
                    fnirsFilters[label] = .lowpass(fs: opticsNativeFs, cutoffHz: Self.outputRateHz / 2.0)
                    opticsColumnBaseline[label] = channelCalibration.baselineIntensity[index]
                }
            }
        }
        opticsSampleCounter = 0
        opticsLabelIndex = [:]

        accelFilters = [
            "ACC_X": .lowpass(fs: accelNativeFs, cutoffHz: Self.outputRateHz / 2.0),
            "ACC_Y": .lowpass(fs: accelNativeFs, cutoffHz: Self.outputRateHz / 2.0),
            "ACC_Z": .lowpass(fs: accelNativeFs, cutoffHz: Self.outputRateHz / 2.0),
        ]
        accelSampleCounter = 0
        accelLabelIndex = [:]

        self.expectedEvents = expectedEvents
        eventState = [:]
    }

    public func ingest(_ batches: [MuseDecodedBatch]) {
        for batch in batches {
            switch batch.sensorType {
            case .eeg where recordFlags.eeg: processEEG(batch)
            case .optics where recordFlags.nirs: processOptics(batch)
            case .accGyro where recordFlags.accel: processAccel(batch)
            default: break
            }
        }
    }

    // MARK: Event design matrix

    /// Starts (or extends) an indefinite "1" segment for `eventName`'s regressor column, if
    /// `eventName` is one of the task's `expectedEvents`. Call from a matching Muse Block Start
    /// mark. No-op for names outside `expectedEvents`.
    public func markEventStart(_ eventName: String) {
        guard expectedEvents.contains(eventName) else { return }
        eventState[eventName] = .indefinite
    }

    /// Ends an indefinite "1" segment started by `markEventStart(_:)`, if `eventName` is one of
    /// the task's `expectedEvents`. Call from a matching Muse Block End mark. No-op for names
    /// outside `expectedEvents` or with no segment currently active.
    public func markEventEnd(_ eventName: String) {
        guard expectedEvents.contains(eventName) else { return }
        eventState.removeValue(forKey: eventName)
    }

    /// Starts a "1" segment for `eventName`'s regressor column that automatically expires
    /// `durationSeconds` after `at`, if `eventName` is one of the task's `expectedEvents`. Call
    /// from a Muse Fixed Duration Event mark. No-op for names outside `expectedEvents`.
    public func markEventDuration(_ eventName: String, durationSeconds: Double, at time: Double) {
        guard expectedEvents.contains(eventName) else { return }
        eventState[eventName] = .expiring(until: time + max(0, durationSeconds))
    }

    /// Produces one ~4Hz event design-matrix output tick: one 0/1 value per `expectedEvents`
    /// name, expiring any `.expiring` segments whose deadline has passed. Driven by a dedicated
    /// wall-clock timer in `MuseCentralManager` (independent of any one sensor's sample rate),
    /// since the event regressor must keep advancing even if every data modality is disabled
    /// for a task.
    public func tickEventRegressor(at time: Double) {
        guard !expectedEvents.isEmpty else { return }

        var values: [String: Double] = [:]
        for name in expectedEvents {
            switch eventState[name] {
            case .indefinite:
                values[name] = 1
            case .expiring(let until):
                if time >= until {
                    eventState.removeValue(forKey: name)
                    values[name] = 0
                } else {
                    values[name] = 1
                }
            case .none:
                values[name] = 0
            }
        }
        onEventRegressorSample?(MuseEventRegressorSample(time: time, values: values))
    }

    // MARK: EEG

    private func processEEG(_ batch: MuseDecodedBatch) {
        if eegLabelIndex.isEmpty {
            eegLabelIndex = Dictionary(uniqueKeysWithValues: batch.channelLabels.enumerated().map { ($0.element, $0.offset) })
        }
        let bandRanges = eegBands.map { $0.range }

        for sample in batch.samples {
            for electrode in eegElectrodes {
                guard let idx = eegLabelIndex["EEG_\(electrode.rawValue)"], idx < sample.values.count,
                      let filter = eegFilters[electrode]
                else { continue }
                let filtered = filter.process(Double(sample.values[idx]))
                eegWindows[electrode, default: []].append(filtered)
                if let count = eegWindows[electrode]?.count, count > eegWindowSize {
                    eegWindows[electrode]?.removeFirst(count - eegWindowSize)
                }
            }

            eegSampleCounter += 1
            guard eegSampleCounter >= eegHopSize else { continue }
            eegSampleCounter = 0

            guard eegElectrodes.allSatisfy({ (eegWindows[$0]?.count ?? 0) >= eegWindowSize }) else { continue }

            var power: [MuseEEGElectrode: [MuseEEGBand: Double]] = [:]
            for electrode in eegElectrodes {
                guard let window = eegWindows[electrode] else { continue }
                let powers = eegAnalyzer.bandPowers(signal: window, bands: bandRanges)
                power[electrode] = Dictionary(uniqueKeysWithValues: zip(eegBands, powers))
            }
            onEEGBandPowerSample?(MuseEEGBandPowerSample(time: sample.time, power: power))
        }
    }

    // MARK: fNIRS

    private func processOptics(_ batch: MuseDecodedBatch) {
        guard let calibration, !fnirsFilters.isEmpty else { return }
        if opticsLabelIndex.isEmpty {
            opticsLabelIndex = Dictionary(uniqueKeysWithValues: batch.channelLabels.enumerated().map { ($0.element, $0.offset) })
        }

        for sample in batch.samples {
            for (label, filter) in fnirsFilters {
                guard let idx = opticsLabelIndex[label], idx < sample.values.count,
                      let baseline = opticsColumnBaseline[label], baseline > 0
                else { continue }
                let raw = Double(sample.values[idx])
                let od = raw > 0 ? -log10(raw / baseline) : 0
                fnirsLastFiltered[label] = filter.process(od)
            }

            opticsSampleCounter += 1
            guard opticsSampleCounter >= opticsDecimationFactor else { continue }
            opticsSampleCounter = 0

            var hbo2: [MuseFNIRSChannel: Double] = [:]
            var hbr: [MuseFNIRSChannel: Double] = [:]
            for (channel, channelCalibration) in calibration.channels {
                var odVector: [Double] = []
                var complete = true
                for label in channelCalibration.columnLabels {
                    guard let value = fnirsLastFiltered[label] else { complete = false; break }
                    odVector.append(value)
                }
                guard complete else { continue }
                hbo2[channel] = zip(channelCalibration.hbo2Coefficients, odVector).reduce(0) { $0 + $1.0 * $1.1 }
                hbr[channel] = zip(channelCalibration.hbrCoefficients, odVector).reduce(0) { $0 + $1.0 * $1.1 }
            }
            guard !hbo2.isEmpty else { continue }
            onFNIRSSample?(MuseFNIRSRealtimeSample(time: sample.time, hbo2: hbo2, hbr: hbr))
        }
    }

    // MARK: Accelerometer

    private func processAccel(_ batch: MuseDecodedBatch) {
        if accelLabelIndex.isEmpty {
            accelLabelIndex = Dictionary(uniqueKeysWithValues: batch.channelLabels.enumerated().map { ($0.element, $0.offset) })
        }

        for sample in batch.samples {
            var filteredXYZ: [Double] = [0, 0, 0]
            for (axisIndex, label) in ["ACC_X", "ACC_Y", "ACC_Z"].enumerated() {
                guard let idx = accelLabelIndex[label], idx < sample.values.count, let filter = accelFilters[label] else {
                    continue
                }
                filteredXYZ[axisIndex] = filter.process(Double(sample.values[idx]))
            }

            accelSampleCounter += 1
            guard accelSampleCounter >= accelDecimationFactor else { continue }
            accelSampleCounter = 0

            onAccelSample?(MuseAccelRealtimeSample(time: sample.time, x: filteredXYZ[0], y: filteredXYZ[1], z: filteredXYZ[2]))
        }
    }
}
