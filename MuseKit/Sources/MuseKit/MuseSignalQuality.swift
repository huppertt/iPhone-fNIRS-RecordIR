//
//  MuseSignalQuality.swift
//  MuseKit
//
//  On-device fNIRS channel-quality estimation for the "Check Signals" flow: a Swift port of
//  the windowed Scalp Coupling Index (SCI) metric used in `Example_fNIRS.ipynb`'s
//  `calculate_sci` (itself a generalized port of `cedalion.sigproc.quality.sci`, Pollonini et
//  al. 2014/2016). Keep the cardiac band, window length, and SCI formula here in sync with the
//  notebook if either changes.
//
//  Uses the same 2-wavelength (NIR 730nm + IR 850nm) formula uniformly for all four channels
//  (long and short alike) as the notebook settled on, since mixing 2- and 3-wavelength SCI
//  puts channels on non-comparable numeric scales (see the notebook's SCI markdown for the
//  full writeup) -- and the on-device check only needs comparability across channels/threshold
//  crossing, not the absolute 3-wavelength value.
//
//  The cardiac component is extracted with a single RBJ-cookbook bandpass biquad, applied
//  forward then backward (mirrors `scipy.signal.filtfilt`'s zero-phase behavior using one
//  second-order section instead of a 4th-order Butterworth) -- adequate for isolating the
//  cardiac pulsation for a threshold-crossing quality gate on-device, without needing a DSP
//  library dependency.
//

import Foundation

/// Three-level signal-quality grade shared by fNIRS SCI and EEG amplitude checks: `.excellent`
/// and `.good` both count as passing contact (gate "Run Tasks"/allow manual advance), `.poor`
/// does not. Only an all-`.excellent` result auto-advances past the results screen.
public enum MuseSignalQualityLevel {
    case excellent
    case good
    case poor

    /// `.excellent` or `.good` -- i.e. acceptable contact, not necessarily ideal.
    public var isAcceptable: Bool { self != .poor }
}

/// One of the four fNIRS optode positions on a Muse S (Optics16/`p1041`) headset.
public enum MuseFNIRSChannel: String, CaseIterable {
    case leftLong = "LONG_LEFT"
    case rightLong = "LONG_RIGHT"
    case leftShort = "SHORT_LEFT"
    case rightShort = "SHORT_RIGHT"

    public var displayName: String {
        switch self {
        case .leftLong: return "Left (long)"
        case .rightLong: return "Right (long)"
        case .leftShort: return "Left (short)"
        case .rightShort: return "Right (short)"
        }
    }

    public var isShort: Bool {
        self == .leftShort || self == .rightShort
    }

    public var isLeft: Bool {
        self == .leftShort || self == .leftLong
    }
}

/// SCI result for a single channel.
public struct MuseFNIRSChannelQuality: Identifiable {
    public var id: String { channel.rawValue }
    public let channel: MuseFNIRSChannel
    public let sci: Double
    public let level: MuseSignalQualityLevel

    /// `.excellent` or `.good` -- acceptable scalp contact.
    public var isGood: Bool { level.isAcceptable }
}

/// Result of a full fNIRS signal-quality check across all four channels.
public struct MuseFNIRSQualityReport {
    public let poorThreshold: Double
    public let excellentThreshold: Double
    public let channels: [MuseFNIRSChannelQuality]

    /// True if every channel is at least `.good` (acceptable contact, not necessarily ideal).
    public var allGood: Bool { channels.allSatisfy(\.isGood) }
    /// True if every channel is `.excellent` -- required to auto-advance past results.
    public var allExcellent: Bool { !channels.isEmpty && channels.allSatisfy { $0.level == .excellent } }
    public var failingChannels: [MuseFNIRSChannelQuality] { channels.filter { $0.level == .poor } }

    public func quality(for channel: MuseFNIRSChannel) -> MuseFNIRSChannelQuality? {
        channels.first { $0.channel == channel }
    }
}

/// The four EEG electrode positions on a Muse S headset (10-20 system), plus the frontal
/// reference. Kept here (rather than only in the app UI layer) so the future real EEG quality
/// check and today's placeholder visualization share one source of truth for naming/positions.
public enum MuseEEGElectrode: String, CaseIterable {
    case af7 = "AF7"
    case af8 = "AF8"
    case tp9 = "TP9"
    case tp10 = "TP10"
    /// Frontal reference electrode. Never has a pass/fail quality value of its own.
    case fpz = "FPZ"

    public var displayName: String { rawValue }

    public var isReference: Bool { self == .fpz }

    public var isLeft: Bool { self == .af7 || self == .tp9 }
}

/// Amplitude-based quality result for a single EEG electrode, from
/// `MuseEEGQualityEstimator.evaluate`.
public struct MuseEEGElectrodeQuality: Identifiable {
    public var id: String { electrode.rawValue }
    public let electrode: MuseEEGElectrode
    /// Standard deviation of the (mean-centered) raw EEG signal, in microvolts.
    public let stdMicrovolts: Double
    public let level: MuseSignalQualityLevel

    /// `.excellent` or `.good` -- acceptable contact.
    public var isGood: Bool { level.isAcceptable }
}

/// EEG signal-quality result: per-electrode amplitude-based contact quality, plus a device
/// orientation check (is the headband likely upside down?) derived from the accelerometer.
/// See `MuseEEGQualityEstimator`/`MuseOrientationEstimator` and `EEG_Quality_Test.ipynb` for the
/// live-data experiment behind these thresholds.
public struct MuseEEGQualityReport {
    public let excellentThresholdMicrovolts: Double
    public let poorThresholdMicrovolts: Double
    public let electrodes: [MuseEEGElectrodeQuality]
    /// True if the accelerometer indicates the headband is likely worn upside down (or set
    /// down some other way that reads the same -- see `MuseOrientationEstimator`).
    public let isLikelyUpsideDown: Bool
    /// True only for the placeholder returned before any real check has run, so the UI can
    /// distinguish "not yet measured" (neutral markers) from a real, possibly-passing result.
    public let isPlaceholder: Bool

    /// True if every electrode is at least `.good` (acceptable contact, not necessarily ideal).
    public var allElectrodesGood: Bool { !electrodes.isEmpty && electrodes.allSatisfy(\.isGood) }
    /// True if every electrode is `.excellent` -- required (along with fNIRS and orientation)
    /// to auto-advance past results.
    public var allExcellent: Bool { !electrodes.isEmpty && electrodes.allSatisfy { $0.level == .excellent } }
    public var failingElectrodes: [MuseEEGElectrodeQuality] { electrodes.filter { $0.level == .poor } }

    /// Overall EEG pass/fail: every electrode must be at least `.good`, and the device must not
    /// appear to be worn upside down.
    public var passed: Bool { allElectrodesGood && !isLikelyUpsideDown }

    public func quality(for electrode: MuseEEGElectrode) -> MuseEEGElectrodeQuality? {
        electrodes.first { $0.electrode == electrode }
    }

    /// Shown before any "Check Signals" run has completed.
    public static let placeholder = MuseEEGQualityReport(
        excellentThresholdMicrovolts: MuseEEGQualityEstimator.excellentThresholdMicrovolts,
        poorThresholdMicrovolts: MuseEEGQualityEstimator.poorThresholdMicrovolts,
        electrodes: [],
        isLikelyUpsideDown: false,
        isPlaceholder: true
    )
}

/// Combined signal-quality result surfaced to the app after a "Check Signals" run.
public struct MuseSignalQualityReport {
    public let fnirs: MuseFNIRSQualityReport?
    public let eeg: MuseEEGQualityReport

    /// Overall pass/fail gating the "Run Tasks" flow: every fNIRS channel and EEG electrode
    /// must be at least `.good`, and the device must not appear to be worn upside down.
    public var passed: Bool {
        (fnirs?.allGood ?? false) && eeg.passed
    }

    /// True only when every channel/electrode is `.excellent` and the device is not upside
    /// down -- gates auto-advance (vs. `passed`, which also allows manual advance on `.good`).
    public var allExcellent: Bool {
        (fnirs?.allExcellent ?? false) && eeg.allExcellent && !eeg.isLikelyUpsideDown
    }
}

/// Computes `MuseEEGQualityReport`s from buffered raw EEG (and accelerometer, for orientation)
/// samples collected during a signal check.
///
/// The metric and thresholds below come from a live 4-condition experiment (device worn
/// properly / upside down / poorly / not at all -- see `EEG_Quality_Test.ipynb`), which found
/// that a spectral theta-alpha/high-frequency power ratio was too noisy in a single ~20s trial
/// to threshold reliably, while the much simpler raw-amplitude standard deviation cleanly
/// separated good contact (~5-58 uV) from poor/no contact (~65-570+ uV). Device orientation is
/// determined independently and far more reliably from the accelerometer than from any EEG
/// signal-quality metric -- see `MuseOrientationEstimator`.
public enum MuseEEGQualityEstimator {
    /// A channel's raw EEG standard deviation strictly below this (microvolts) is `.excellent`.
    public static let excellentThresholdMicrovolts = 60.0
    /// A channel's raw EEG standard deviation at or above this (microvolts) is `.poor` --
    /// either not touching skin, or picking up movement/EMG artifact rather than a clean
    /// cortical signal. Between the two thresholds is `.good`.
    public static let poorThresholdMicrovolts = 80.0

    /// Computes a per-electrode report from buffered raw EEG samples, or `nil` if none of the
    /// four scalp electrodes (AF7/AF8/TP9/TP10) have data.
    ///
    /// - Parameter columns: one raw EEG sample array per `MuseChannelLabels.eeg` column name
    ///   (e.g. `"EEG_AF7"`), in microvolts.
    /// - Parameter isLikelyUpsideDown: orientation result from
    ///   `MuseOrientationEstimator.evaluate`, folded into the returned report.
    public static func evaluate(columns: [String: [Float]], isLikelyUpsideDown: Bool) -> MuseEEGQualityReport? {
        var electrodeQualities: [MuseEEGElectrodeQuality] = []
        for electrode in MuseEEGElectrode.allCases where !electrode.isReference {
            guard let samples = columns["EEG_\(electrode.rawValue)"], samples.count > 1 else { continue }
            let std = standardDeviation(samples.map(Double.init))
            electrodeQualities.append(
                MuseEEGElectrodeQuality(electrode: electrode, stdMicrovolts: std, level: level(forStdMicrovolts: std))
            )
        }
        guard !electrodeQualities.isEmpty else { return nil }
        return MuseEEGQualityReport(
            excellentThresholdMicrovolts: excellentThresholdMicrovolts,
            poorThresholdMicrovolts: poorThresholdMicrovolts,
            electrodes: electrodeQualities,
            isLikelyUpsideDown: isLikelyUpsideDown,
            isPlaceholder: false
        )
    }

    private static func level(forStdMicrovolts std: Double) -> MuseSignalQualityLevel {
        if std < excellentThresholdMicrovolts { return .excellent }
        if std < poorThresholdMicrovolts { return .good }
        return .poor
    }

    private static func standardDeviation(_ x: [Double]) -> Double {
        guard !x.isEmpty else { return 0 }
        let mean = x.reduce(0, +) / Double(x.count)
        let variance = x.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(x.count)
        return variance.squareRoot()
    }
}

/// Determines whether the headband is likely worn upside down from the accelerometer's
/// vertical (Z) axis, which reads the direction gravity is pulling relative to the device's own
/// frame. Confirmed with a live A/B test (`EEG_Quality_Test.ipynb`): mean `ACC_Z` was strongly
/// positive (~+0.95) worn normally and strongly negative (~-0.96) worn upside down.
public enum MuseOrientationEstimator {
    /// Mean `ACC_Z` below this is flagged as "likely upside down (or off-head/badly tilted)".
    public static let upsideDownAccZThreshold = 0.0

    /// - Parameter accZ: buffered `ACC_Z` samples (g) collected during a signal check.
    public static func evaluate(accZ: [Float]) -> Bool? {
        guard !accZ.isEmpty else { return nil }
        let mean = accZ.reduce(0.0) { $0 + Double($1) } / Double(accZ.count)
        return mean < upsideDownAccZThreshold
    }
}

/// Computes `MuseFNIRSQualityReport`s from buffered raw optics samples collected during a
/// signal check.
public enum MuseFNIRSQualityEstimator {
    /// SCI values strictly below this are `.poor` -- the user should be told to reposition the
    /// headset. At/above this (and below `sciExcellentThreshold`) is `.good`.
    public static let sciPoorThreshold = 0.75
    /// SCI values at or above this are `.excellent`.
    public static let sciExcellentThreshold = 0.9

    /// Cardiac pulsation passband (Hz), matching `calculate_sci`'s defaults in
    /// `Example_fNIRS.ipynb`.
    public static let cardiacBandHz: (fmin: Double, fmax: Double) = (0.5, 2.5)

    /// Non-overlapping SCI window length (seconds), matching the notebook's `sci_window_length`.
    public static let windowLengthSeconds = 10.0

    /// Computes a full four-channel report from buffered optics samples, or `nil` if there
    /// isn't enough data (e.g. too little was collected, or the two long-reach wavelength
    /// columns this needs aren't present in `columns`).
    ///
    /// - Parameters:
    ///   - times: wall-clock timestamps (seconds) for each decoded optics sample, in order.
    ///   - columns: one raw amplitude array per `MuseChannelLabels.optics16` column name,
    ///     each the same length as `times`.
    public static func evaluate(times: [Double], columns: [String: [Float]]) -> MuseFNIRSQualityReport? {
        guard times.count > 1, let firstTime = times.first, let lastTime = times.last, lastTime > firstTime else {
            return nil
        }
        let fs = Double(times.count - 1) / (lastTime - firstTime)
        guard fs.isFinite, fs > 0 else { return nil }

        guard let nmA = MuseOptics16Wavelength.block2Nm, let nmB = MuseOptics16Wavelength.block3Nm else {
            // Both long-reach wavelength blocks must be assigned real wavelengths (not the
            // ambient block) for SCI to be computable.
            return nil
        }

        var channelQualities: [MuseFNIRSChannelQuality] = []
        for channel in MuseFNIRSChannel.allCases {
            let labelA = "OPTICS_\(channel.rawValue)_\(Self.wavelengthTag(nmA))"
            let labelB = "OPTICS_\(channel.rawValue)_\(Self.wavelengthTag(nmB))"
            guard let a = columns[labelA], let b = columns[labelB], a.count == b.count, a.count > 1 else {
                continue
            }
            guard let sci = medianSCI(a.map(Double.init), b.map(Double.init), fs: fs) else { continue }
            channelQualities.append(
                MuseFNIRSChannelQuality(channel: channel, sci: sci, level: level(forSCI: sci))
            )
        }

        guard channelQualities.count == MuseFNIRSChannel.allCases.count else { return nil }
        return MuseFNIRSQualityReport(
            poorThreshold: sciPoorThreshold,
            excellentThreshold: sciExcellentThreshold,
            channels: channelQualities
        )
    }

    /// Internal (rather than private) so `@testable import` unit tests can exercise the
    /// threshold boundaries directly.
    static func level(forSCI sci: Double) -> MuseSignalQualityLevel {
        if sci >= sciExcellentThreshold { return .excellent }
        if sci >= sciPoorThreshold { return .good }
        return .poor
    }

    private static func wavelengthTag(_ nm: Double) -> String {
        String(format: "%.0f", nm)
    }

    /// Median SCI across non-overlapping `windowLengthSeconds` windows; falls back to a single
    /// whole-recording window if there isn't enough data for even one full window.
    private static func medianSCI(_ a: [Double], _ b: [Double], fs: Double) -> Double? {
        let cardiacA = extractCardiacBand(a, fs: fs)
        let cardiacB = extractCardiacBand(b, fs: fs)

        var windows = sciPerWindow(cardiacA, cardiacB, samplesPerWindow: max(2, Int((windowLengthSeconds * fs).rounded())))
        if windows.isEmpty {
            windows = sciPerWindow(cardiacA, cardiacB, samplesPerWindow: cardiacA.count)
        }
        guard !windows.isEmpty else { return nil }
        return median(windows)
    }

    private static func sciPerWindow(_ a: [Double], _ b: [Double], samplesPerWindow: Int) -> [Double] {
        guard samplesPerWindow >= 2 else { return [] }
        let nWindows = a.count / samplesPerWindow
        guard nWindows >= 1 else { return [] }

        var results: [Double] = []
        results.reserveCapacity(nWindows)
        for windowIndex in 0..<nWindows {
            let range = (windowIndex * samplesPerWindow)..<((windowIndex + 1) * samplesPerWindow)
            let wa = a[range]
            let wb = b[range]
            let meanA = wa.reduce(0, +) / Double(wa.count)
            let meanB = wb.reduce(0, +) / Double(wb.count)

            var crossSum = 0.0
            var varA = 0.0
            var varB = 0.0
            for (va, vb) in zip(wa, wb) {
                let da = va - meanA
                let db = vb - meanB
                crossSum += da * db
                varA += da * da
                varB += db * db
            }
            let n = Double(wa.count)
            let stdA = sqrt(varA / n)
            let stdB = sqrt(varB / n)
            guard stdA > 0, stdB > 0 else { continue }
            results.append((crossSum / n) / (stdA * stdB))
        }
        return results
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 0 {
            return (sorted[mid - 1] + sorted[mid]) / 2.0
        }
        return sorted[mid]
    }

    /// Zero-phase (forward-backward) bandpass filtering of `x` to the cardiac band, using a
    /// single RBJ-cookbook constant-0dB-peak-gain bandpass biquad.
    private static func extractCardiacBand(_ x: [Double], fs: Double) -> [Double] {
        let f0 = sqrt(cardiacBandHz.fmin * cardiacBandHz.fmax)
        let bandwidth = cardiacBandHz.fmax - cardiacBandHz.fmin
        let q = f0 / bandwidth
        let biquad = Biquad.bandpass(fs: fs, f0: f0, q: q)

        let forward = biquad.apply(to: x)
        let backward = biquad.apply(to: Array(forward.reversed()))
        return Array(backward.reversed())
    }
}

/// A single biquad (second-order IIR) filter section, direct form I.
private struct Biquad {
    let b0, b1, b2, a1, a2: Double

    /// RBJ Audio EQ Cookbook constant-0dB-peak-gain bandpass design.
    static func bandpass(fs: Double, f0: Double, q: Double) -> Biquad {
        let w0 = 2.0 * Double.pi * f0 / fs
        let alpha = sin(w0) / (2.0 * q)
        let cosw0 = cos(w0)

        let a0 = 1.0 + alpha
        return Biquad(
            b0: alpha / a0,
            b1: 0.0,
            b2: -alpha / a0,
            a1: (-2.0 * cosw0) / a0,
            a2: (1.0 - alpha) / a0
        )
    }

    func apply(to x: [Double]) -> [Double] {
        var y = [Double](repeating: 0, count: x.count)
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        for i in 0..<x.count {
            let xi = x[i]
            let yi = b0 * xi + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            y[i] = yi
            x2 = x1
            x1 = xi
            y2 = y1
            y1 = yi
        }
        return y
    }
}
