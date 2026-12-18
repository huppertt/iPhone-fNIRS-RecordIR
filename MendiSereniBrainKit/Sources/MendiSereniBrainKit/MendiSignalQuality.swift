//
//  SignalQuality.swift
//  MendiSereniBrainKit
//
//  On-device signal-quality estimation for the "Check Data Quality" step of the device-connect
//  flow (see DeviceConnectView.swift). This is a port of the Scalp Coupling Index (SCI) metric
//  and windowed-median/bandpass approach used in the fNIRS_iOS app's `MuseSignalQuality.swift`
//  (itself a Swift port of `cedalion.sigproc.quality.sci`, Pollonini et al. 2014/2016), adapted
//  for the Mendi hardware in this app: only two wavelengths (no red/ambient) and three fNIRS
//  channels total (left long, right long, one shared short-separation channel) instead of four.
//
// The SereniBrain headset has one raw-ADC forehead channel. Muse EEG uses its separate MuseKit
// quality path and is not affected by these device-specific thresholds.
//

import Foundation

/// Three-level signal-quality grade shared by fNIRS SCI and EEG amplitude checks: `.excellent`
/// and `.good` both count as passing contact, `.poor` does not.
public enum SignalQualityLevel {
    case excellent
    case good
    case poor

    /// `.excellent` or `.good` -- i.e. acceptable contact, not necessarily ideal.
    public var isAcceptable: Bool { self != .poor }
}

/// The three fNIRS optode positions on the Mendi headset: two long-separation channels
/// (left/right) plus a single shared short-separation channel used for superficial/systemic
/// signal removal.
public enum NIRSChannel: String, CaseIterable, Identifiable {
    case leftLong = "Left (long)"
    case rightLong = "Right (long)"
    case short = "Short-separation"

    public var id: String { rawValue }
    public var displayName: String { rawValue }
    public var isShort: Bool { self == .short }
}

/// Signal-quality result for a single fNIRS channel.
public struct NIRSChannelQuality: Identifiable {
    public var id: String { channel.rawValue }
    public let channel: NIRSChannel
    /// Scalp-coupling index. RETAINED FOR REFERENCE ONLY -- it does not discriminate contact
    /// on this device (see `NIRSQualityEstimator.sciPoorThreshold`). Do not gate on it.
    public let sci: Double
    /// Cardiac-band signal-to-noise ratio in dB -- the metric `level` is actually derived
    /// from. See `NIRSQualityEstimator.cardiacSNR`.
    public let cardiacSNRdB: Double
    public let level: SignalQualityLevel

    /// `.excellent` or `.good` -- acceptable scalp contact.
    public var isGood: Bool { level.isAcceptable }
}

/// Result of a full fNIRS signal-quality check across all three channels.
public struct NIRSQualityReport {
    public let poorThreshold: Double
    public let excellentThreshold: Double
    public let channels: [NIRSChannelQuality]
    /// Ambient room-light contamination measured over the same window, if it could be
    /// estimated. See `AmbientLightReport`.
    public var ambient: AmbientLightReport? = nil

    /// True if every channel is at least `.good` (acceptable contact, not necessarily ideal).
    public var allGood: Bool { !channels.isEmpty && channels.allSatisfy(\.isGood) }
    /// True if every channel is `.excellent`.
    public var allExcellent: Bool { !channels.isEmpty && channels.allSatisfy { $0.level == .excellent } }
    public var failingChannels: [NIRSChannelQuality] { channels.filter { $0.level == .poor } }

    public func quality(for channel: NIRSChannel) -> NIRSChannelQuality? {
        channels.first { $0.channel == channel }
    }
}

/// How badly mains-powered room lighting is contaminating the raw optode intensities.
///
/// The Mendi has no ambient/dark reference channel, so room light adds directly to every
/// intensity. Because the detector samples at ~31.2Hz, 120Hz mains flicker (100Hz in 50Hz
/// regions) aliases down to a few Hz and lands right on top of the cardiac band that SCI
/// measures. A lights-on/lights-off comparison showed this artifact can be 16-53x larger
/// than the physiological signal, which both corrupts SCI and inflates the raw DC used as
/// the MBLL baseline by 2-6x. Detecting it is therefore worth surfacing to the user.
public struct AmbientLightReport {
    /// Amplitude at the aliased mains frequency as a fraction of mean DC, taken as the
    /// median across all channel/wavelength series.
    public let ratio: Double
    /// The aliased frequency (Hz) the amplitude was measured at.
    public let aliasHz: Double

    /// Ratios at or above this mean room lighting is materially contaminating the signal.
    ///
    /// This is a HARD PRECONDITION, not a cosmetic warning. The 6-block sweep showed that
    /// with room lights on, on-head cardiac SNR collapses from 19.6-29.1 dB to 1.7-7.3 dB and
    /// overlaps off-head completely -- aliased mains flicker lands inside the cardiac band, so
    /// no contact metric can work. A data-quality check under room light is not merely noisy,
    /// it is uninterpretable.
    ///
    /// CALIBRATED on the 6-block sweep (on-head/off-head x lights on/off), scored with the
    /// band-max estimator and swept over fs in 31.05-31.35Hz to confirm the value does not
    /// depend on the sample-rate estimate (see `ambientLight` for why that matters):
    ///     room lights ON  -> 0.2285 - 2.5962
    ///     room lights OFF -> 0.0030 - 0.0064
    /// A 36x gap separates the worst case of each. 0.04 is the geometric midpoint, ~6x clear
    /// on both sides, and every one of the 42 (window x fs) combinations lands on the correct
    /// side of it.
    ///
    /// Supersedes 0.0020/0.0025/0.006, which were tuned for the single-frequency estimator.
    /// Those thresholds separated the data they were fitted on, but only because every window
    /// happened to be scored at a consistent, accurate fs; they are not comparable to this one
    /// and are meaningless against the band-max value.
    ///
    /// Measured on the UNCORRECTED wavelength fields. Ambient subtraction removes the very
    /// flicker this detects (0.0121 -> 0.0011 on the lights-flashing segment of the cover
    /// test), so the caller must pass raw series here -- see `evaluate(fs:channels:ambientChannels:)`.
    ///
    /// The MEDIAN across channels is used rather than the worst, so that a single dim or
    /// poorly coupled optode cannot raise a false alarm on its own.
    public static let contaminatedThreshold = 0.04

    public var isContaminated: Bool { ratio >= Self.contaminatedThreshold }
}


/// Amplitude-based quality result for the single forehead EEG channel.
public struct EEGChannelQuality {
    public let stdRawUnits: Double
    public let peakToPeakRawUnits: Double
    public let flatline: Bool
    public let artifactFraction: Double
    public let level: SignalQualityLevel

    /// `.excellent` or `.good` -- acceptable contact.
    public var isGood: Bool { level.isAcceptable }
}

/// EEG signal-quality result for the single forehead channel.
public struct EEGQualityReport {
    public let excellentThresholdRawUnits: Double
    public let poorThresholdRawUnits: Double
    public let channel: EEGChannelQuality?

    public var allGood: Bool { channel?.isGood ?? false }
    public var allExcellent: Bool { channel?.level == .excellent }
}

/// Combined fNIRS + EEG signal-quality result surfaced after a "Check Data Quality" run.
public struct DeviceSignalQualityReport {
    public let fnirs: NIRSQualityReport?
    public let eeg: EEGQualityReport?
    /// Whether the EEG headset was connected/streaming during this check -- the EEG device is
    /// optional, so a `nil`/failing EEG result never blocks `passed` on its own.
    public let eegConnected: Bool

    /// Overall gate for moving on to data collection: only the fNIRS channels are required.
    ///
    /// Room-light contamination fails the check outright. With the lights on, cardiac SNR on
    /// a correctly-worn headset drops into the same range as a headset sitting on the desk
    /// (1.7-7.3 dB vs 2.5-9.3 dB), so a "pass" under those conditions would be meaningless --
    /// the check cannot tell contact from no contact at all. Better to tell the user to dim
    /// the lights than to certify a measurement we know we cannot make.
    public var passed: Bool {
        guard let fnirs, fnirs.allGood else { return false }
        return !(fnirs.ambient?.isContaminated ?? false)
    }
    public var allExcellent: Bool {
        (fnirs?.allExcellent ?? false) && (!eegConnected || (eeg?.allExcellent ?? false))
    }
}

/// Computes `NIRSQualityReport`s from buffered raw two-wavelength optode samples collected
/// during a signal check.
public enum NIRSQualityEstimator {
    /// SCI THRESHOLDS -- DEPRECATED AS A CONTACT GATE.
    ///
    /// A 6-block on-head/off-head x lights-on/off sweep (360s, `mendi_quality_sweep`) showed
    /// SCI does NOT separate scalp contact on this device, under any lighting:
    ///
    ///     lights OFF: on-head 0.58-0.88 | off-head 0.41-0.66   OVERLAP
    ///     lights ON : on-head 0.71-0.99 | off-head 0.93-0.97   OVERLAP (inverted!)
    ///
    /// The off-head, lights-on block scored the HIGHEST SCI of the entire recording
    /// (0.965/0.976/0.967). The cause is structural: with the corrected channel mapping both
    /// wavelengths of an optode share ONE detector, so any common-mode input -- room light,
    /// dark current, drift -- correlates them regardless of whether photons ever entered
    /// tissue. SCI assumes the two wavelengths are independent measurements; here they are
    /// not. Ambient subtraction does not fix it (off-head, dark: 0.785/0.569/0.641 corrected
    /// vs 0.898/0.856/0.872 uncorrected -- both overlap the on-head range).
    ///
    /// `sci` is still computed and surfaced for reference, but `level` is derived from
    /// `cardiacSNR` instead. These constants remain only to populate the report's display
    /// bounds.
    public static let sciPoorThreshold = 0.75
    /// SCI values at or above this are `.excellent`.
    public static let sciExcellentThreshold = 0.9

    /// Cardiac-band SNR (dB) strictly below this is `.poor` -- no usable scalp contact.
    ///
    /// CALIBRATED against the 6-block sweep, using 10s epochs with 5s trimmed at each block
    /// edge. With room lights OFF the separation is clean on every channel:
    ///
    ///     channel   on-head (min)   off-head (max)   gap
    ///     Left        19.6 dB          10.4 dB      +9.2 dB
    ///     Right       22.8 dB           8.6 dB     +14.2 dB
    ///     SS          27.0 dB           6.9 dB     +20.1 dB
    ///
    /// 15 dB sits inside all three gaps. Pooling the worst channel per epoch gives on-head
    /// 19.6-29.1 dB vs off-head 2.6-6.1 dB -- a 13.5 dB margin with no overlap.
    ///
    /// IMPORTANT: this separation holds ONLY with room lights off. With lights on, on-head
    /// SNR collapses to 1.7-7.3 dB and overlaps off-head entirely, because aliased mains
    /// flicker lands in the cardiac band. Room light is therefore a hard precondition, not a
    /// soft warning -- see `AmbientLightReport.isContaminated`.
    public static let snrPoorThresholdDB = 15.0
    /// Cardiac-band SNR (dB) at or above this is `.excellent`.
    ///
    /// PROVISIONAL. All on-head epochs in the sweep exceeded 19.6 dB, so this tier is a
    /// comfort margin rather than a validated boundary. Notably the sweep could NOT separate
    /// "well positioned" from "deliberately poorly positioned" -- the poorly-positioned block
    /// actually scored HIGHER (27.4-29.5 dB vs 19.6-27.4 dB), because it still coupled
    /// optically. Treat this as "strong pulse" rather than "well sited".
    public static let snrExcellentThresholdDB = 25.0

    /// Cardiac search band (Hz) for the SNR metric -- narrower than `cardiacBandHz` so the
    /// peak search cannot stray onto respiration below or harmonics above.
    public static let cardiacPeakBandHz: (fmin: Double, fmax: Double) = (0.7, 2.0)
    /// Reference band (Hz) whose median power represents the noise floor.
    public static let noiseBandHz: (fmin: Double, fmax: Double) = (2.5, 6.0)

    /// Cardiac pulsation passband (Hz).
    public static let cardiacBandHz: (fmin: Double, fmax: Double) = (0.5, 2.5)

    /// Non-overlapping SCI window length (seconds).
    public static let windowLengthSeconds = 10.0

    /// One channel's raw two-wavelength samples, in acquisition order.
    public struct ChannelSamples {
        public let channel: NIRSChannel
        public let wavelength1: [Double]
        public let wavelength2: [Double]

        public init(channel: NIRSChannel, wavelength1: [Double], wavelength2: [Double]) {
            self.channel = channel
            self.wavelength1 = wavelength1
            self.wavelength2 = wavelength2
        }
    }

    /// Computes a full three-channel report from buffered raw samples.
    ///
    /// - Parameters:
    ///   - fs: empirical sample rate (Hz) of the collected window -- the Mendi BLE stream
    ///     doesn't carry per-sample timestamps, so callers derive this from
    ///     `sampleCount / wallClockDuration` over the check window.
    ///   - channels: ambient-corrected two-wavelength intensity samples for each channel, used
    ///     for SCI.
    ///   - ambientChannels: the same channels *before* ambient subtraction, used only for the
    ///     room-light warning. Subtracting the Mendi's per-optode ambient field also removes
    ///     the mains flicker this warning keys on, so it must be measured on uncorrected data.
    ///     Defaults to `channels` for callers whose samples are already uncorrected.
    public static func evaluate(fs: Double,
                         channels: [ChannelSamples],
                         ambientChannels: [ChannelSamples]? = nil) -> NIRSQualityReport? {
        guard fs.isFinite, fs > 0 else { return nil }

        var channelQualities: [NIRSChannelQuality] = []
        for entry in channels {
            guard entry.wavelength1.count == entry.wavelength2.count, entry.wavelength1.count > 1 else { continue }
            guard let sci = medianSCI(entry.wavelength1, entry.wavelength2, fs: fs) else { continue }
            // Coupling is judged on the brighter wavelength's cardiac SNR (see
            // `snrPoorThresholdDB`); SCI is reported but not gated on.
            let snr = max(cardiacSNR(entry.wavelength1, fs: fs) ?? -.infinity,
                          cardiacSNR(entry.wavelength2, fs: fs) ?? -.infinity)
            guard snr.isFinite else { continue }
            channelQualities.append(NIRSChannelQuality(channel: entry.channel,
                                                      sci: sci,
                                                      cardiacSNRdB: snr,
                                                      level: level(forSNR: snr)))
        }

        guard !channelQualities.isEmpty else { return nil }
        return NIRSQualityReport(
            poorThreshold: sciPoorThreshold,
            excellentThreshold: sciExcellentThreshold,
            channels: channelQualities,
            ambient: ambientLight(fs: fs, channels: ambientChannels ?? channels)
        )
    }

    /// Mains frequencies to test for. 120Hz covers 60Hz-mains regions (the flicker is at
    /// twice the line frequency) and 100Hz covers 50Hz-mains regions.
    static let mainsFlickerHz: [Double] = [120.0, 100.0]

    /// Half-width of the band searched around the predicted mains alias. 0.9Hz covers the
    /// alias shift produced by a ~0.2Hz sample-rate error, which is the worst seen on this
    /// device, without reaching far enough to pick up an unrelated spectral line.
    static let aliasSearchHz = 0.9

    /// Estimates room-light contamination by measuring the amplitude at the aliased mains
    /// flicker frequency relative to mean DC, taking the median across all series.
    ///
    /// Sampling a `flicker` Hz sinusoid at `fs` folds it to `|flicker - round(flicker/fs)*fs|`.
    /// At the Mendi's ~31.2Hz that puts 120Hz flicker at ~4.8Hz. We measure there with a
    /// Goertzel rather than a bandpass so the estimate is narrow and needs no filter design.
    ///
    /// The alias is searched over a +/-`aliasSearchHz` band rather than probed at the single
    /// predicted frequency, because that prediction is extremely sensitive to `fs`: the
    /// round() factor is 4 here, so a 0.05Hz error in the sample-rate estimate shifts the
    /// alias by 0.2Hz -- several Goertzel bins at a 20s window. The Mendi's packet rate is
    /// bursty, so that error is routine rather than exceptional. Probing one frequency made
    /// the ratio swing ~40x across fs in 31.05-31.35Hz and, critically, produced a false
    /// "lighting OK" on a genuinely lit room (0.00150 at fs=31.10 vs 0.06689 at fs=31.20) --
    /// a miss on what is now a hard gate. The band max is flat over that same fs range.
    static func ambientLight(fs: Double, channels: [ChannelSamples]) -> AmbientLightReport? {
        guard fs.isFinite, fs > 0 else { return nil }
        let nyquist = fs / 2

        var strongest: AmbientLightReport?
        for flicker in mainsFlickerHz {
            let alias = abs(flicker - (flicker / fs).rounded() * fs)
            // An alias at ~0 or ~Nyquist can't be separated from drift or noise.
            guard alias > 0.5, alias < nyquist - 0.5 else { continue }

            var ratios: [Double] = []
            for entry in channels {
                for series in [entry.wavelength1, entry.wavelength2] {
                    var peak: Double?
                    var hz = max(0.5, alias - aliasSearchHz)
                    while hz <= min(alias + aliasSearchHz, nyquist - 0.5) {
                        if let ratio = toneAmplitudeRatio(series, fs: fs, hz: hz) {
                            peak = max(peak ?? ratio, ratio)
                        }
                        hz += 0.05
                    }
                    if let peak { ratios.append(peak) }
                }
            }
            guard !ratios.isEmpty else { continue }

            let ratio = median(ratios)
            if strongest == nil || ratio > strongest!.ratio {
                strongest = AmbientLightReport(ratio: ratio, aliasHz: alias)
            }
        }
        return strongest
    }

    /// Goertzel amplitude at `hz` as a fraction of the series mean (its DC level).
    private static func toneAmplitudeRatio(_ x: [Double], fs: Double, hz: Double) -> Double? {
        guard x.count > 8 else { return nil }
        let mean = x.reduce(0, +) / Double(x.count)
        guard mean.isFinite, mean != 0 else { return nil }

        let n = Double(x.count)
        let omega = 2 * Double.pi * hz / fs
        let coeff = 2 * cos(omega)
        var s1 = 0.0, s2 = 0.0
        for sample in x {
            let s0 = (sample - mean) + coeff * s1 - s2
            s2 = s1
            s1 = s0
        }
        // Magnitude of the DFT bin, scaled to a sinusoid amplitude.
        let power = s1 * s1 + s2 * s2 - coeff * s1 * s2
        guard power > 0 else { return nil }
        let amplitude = 2 * sqrt(power) / n
        guard amplitude.isFinite else { return nil }
        return amplitude / abs(mean)
    }

    static func level(forSCI sci: Double) -> SignalQualityLevel {
        if sci >= sciExcellentThreshold { return .excellent }
        if sci >= sciPoorThreshold { return .good }
        return .poor
    }

    /// Maps cardiac-band SNR (dB) onto a quality level. This is the gate the UI acts on.
    static func level(forSNR snrDB: Double) -> SignalQualityLevel {
        if snrDB >= snrExcellentThresholdDB { return .excellent }
        if snrDB >= snrPoorThresholdDB { return .good }
        return .poor
    }

    /// Cardiac-band SNR in dB: peak power in the pulse band over the median power in a
    /// higher reference band.
    ///
    /// Chosen over SCI because it is a within-series measure. SCI compares the two
    /// wavelengths against each other, but they share one detector on this device, so
    /// common-mode noise correlates them and SCI stays high even off-head. Asking instead
    /// "is there a narrowband peak at a plausible heart rate, standing above this channel's
    /// own noise floor?" cannot be satisfied by common-mode drift.
    ///
    /// Uses Goertzel probes on a fixed frequency grid rather than an FFT: only ~30 bins are
    /// needed, there is no power-of-two length constraint, and it reuses the machinery
    /// already present for the ambient check.
    static func cardiacSNR(_ x: [Double], fs: Double) -> Double? {
        guard fs.isFinite, fs > 0, x.count > 32 else { return nil }
        let nyquist = fs / 2
        guard noiseBandHz.fmin < nyquist else { return nil }

        // ~0.05Hz spacing resolves a heart rate to about +/-3 bpm, which is ample here.
        let step = 0.05
        func probe(_ lo: Double, _ hi: Double) -> [Double] {
            var out: [Double] = []
            var hz = lo
            while hz <= min(hi, nyquist - 0.5) {
                if let a = toneAmplitudeRatio(x, fs: fs, hz: hz) { out.append(a * a) }
                hz += step
            }
            return out
        }

        let signal = probe(cardiacPeakBandHz.fmin, cardiacPeakBandHz.fmax)
        let noise = probe(noiseBandHz.fmin, noiseBandHz.fmax)
        guard let peak = signal.max(), !noise.isEmpty else { return nil }
        let floorPower = median(noise)
        guard peak > 0, floorPower > 0 else { return nil }
        let db = 10 * log10(peak / floorPower)
        return db.isFinite ? db : nil
    }

    /// Median SCI across non-overlapping `windowLengthSeconds` windows; falls back to a single
    /// whole-recording window if there isn't enough data for even one full window.
    private static func medianSCI(_ a: [Double], _ b: [Double], fs: Double) -> Double? {
        // Normalise each wavelength to its own mean BEFORE filtering. This is the standard
        // SCI formulation (it makes the two wavelengths comparable despite very different DC
        // levels), but here it is also load-bearing for correctness: the biquads start from
        // zero state, so feeding them raw intensities presents a step of ~50000 counts at
        // sample 0. The resulting ringing transient is orders of magnitude larger than the
        // real cardiac signal (~0.5% of DC) and has a near-identical shape in both
        // wavelengths, which drove the correlation to ~1.0 for ANY input -- including two
        // independent white-noise series. Removing the DC first shrinks that step to ~0.
        guard let na = meanNormalised(a), let nb = meanNormalised(b) else { return nil }

        var cardiacA = extractCardiacBand(na, fs: fs)
        var cardiacB = extractCardiacBand(nb, fs: fs)

        // Discard whatever transient survives at the edges. The cardiac passband starts at
        // 0.5Hz, so a 2s guard covers roughly one period of the slowest component.
        let guardSamples = min(Int((2.0 * fs).rounded()), max(0, (cardiacA.count - 2) / 2))
        if guardSamples > 0, cardiacA.count > 2 * guardSamples + 1 {
            cardiacA = Array(cardiacA[guardSamples..<(cardiacA.count - guardSamples)])
            cardiacB = Array(cardiacB[guardSamples..<(cardiacB.count - guardSamples)])
        }

        var windows = sciPerWindow(cardiacA, cardiacB, samplesPerWindow: max(2, Int((windowLengthSeconds * fs).rounded())))
        if windows.isEmpty {
            windows = sciPerWindow(cardiacA, cardiacB, samplesPerWindow: cardiacA.count)
        }
        guard !windows.isEmpty else { return nil }
        return median(windows)
    }

    /// Converts an intensity series to a mean-relative fluctuation (`x/mean - 1`), which is
    /// dimensionless and centred on zero. Returns `nil` if the mean is not usable.
    private static func meanNormalised(_ x: [Double]) -> [Double]? {
        guard !x.isEmpty else { return nil }
        let mean = x.reduce(0, +) / Double(x.count)
        guard mean.isFinite, mean != 0 else { return nil }
        return x.map { $0 / mean - 1.0 }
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
            // Signed zero-lag correlation, clamped to 0...1. The two wavelengths of a
            // correctly paired channel are modulated by the same arterial pulse and therefore
            // move TOGETHER, so a genuinely well-coupled optode gives r > 0. A negative r
            // means the pair is not sharing a cardiac waveform at all, which is a poor
            // channel -- so it is clamped to 0 rather than rectified.
            //
            // An earlier revision used |r| here, on the theory that the aliased ambient-light
            // carrier (see MendiBLE.swift's decodePacket) forced correct pairs negative. A
            // lights-off capture disproved that: with the carrier gone, the high-SNR pair
            // reads r = +0.85 at zero lag (+0.96 allowing sub-sample lag), and the only
            // negative correlations come from the two dim, noise-dominated channels. Taking
            // |r| there would rectify noise into an apparently good score, so it was reverted.
            let r = (crossSum / n) / (stdA * stdB)
            results.append(max(0.0, r))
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

    /// Zero-phase (forward-backward) bandpass filtering of `x` to the cardiac band.
    ///
    /// Two cascaded RBJ-cookbook constant-0dB-peak-gain bandpass biquads are used (so with
    /// the forward-backward pass the effective rolloff is 8th order). A single biquad is not
    /// selective enough for the Mendi: its raw intensities are dominated by 120Hz ambient
    /// mains flicker, which the ~31.2Hz sample rate aliases down to ~4.85Hz where it carries
    /// ~93% of the total variance. One biquad leaves ~19% of that carrier in the passband;
    /// two leave ~1.8%. Because the Mendi's two LED banks are sampled in antiphase, residual
    /// carrier biases a correctly paired 660/805 channel's SCI *downwards*, so under-
    /// filtering systematically understates coupling quality.
    private static func extractCardiacBand(_ x: [Double], fs: Double) -> [Double] {
        let f0 = sqrt(cardiacBandHz.fmin * cardiacBandHz.fmax)
        let bandwidth = cardiacBandHz.fmax - cardiacBandHz.fmin
        let q = f0 / bandwidth
        let biquad = QualityBiquad.bandpass(fs: fs, f0: f0, q: q)

        func filtfilt(_ input: [Double]) -> [Double] {
            let forward = biquad.apply(to: input)
            let backward = biquad.apply(to: Array(forward.reversed()))
            return Array(backward.reversed())
        }

        return filtfilt(filtfilt(x))
    }
}

/// Computes `EEGQualityReport`s from a buffered raw single-channel EEG window.
///
/// Amplitude-based quality estimates for SereniBrain's single forehead channel, in unscaled
/// raw ADC units. A robust band-limited signal is evaluated; original recorded samples remain
/// unchanged.
public enum EEGQualityEstimator {
    /// Strict thresholds used for EEG-only checks.
    static let excellentThresholdRawUnits = 500.0
    static let poorThresholdRawUnits = 3_500.0
    static let flatlineStdRawUnits = 10.0
    static let flatlinePeakToPeakRawUnits = 32.0
    static let artifactStdRawUnits = 3_500.0
    static let artifactPeakToPeakRawUnits = 10_000.0
    static let artifactSubwindowSize = 250
    static let minimumCleanWindowFraction = 0.5

    /// A less restrictive target is used only when fNIRS independently passes its contact and
    /// ambient-light checks. The limits tolerate the SereniBrain's known larger residual drift
    /// while still rejecting flatlines and windows dominated by gross excursions.
    public static let fnirsBackedPoorThresholdRawUnits = 65_000.0
    public static let fnirsBackedArtifactStdRawUnits = 65_000.0
    public static let fnirsBackedArtifactPeakToPeakRawUnits = 350_000.0
    public static let fnirsBackedMinimumCleanWindowFraction = 0.5

    public static func evaluate(
        samples: [Double],
        hasValidFNIRS: Bool = false,
        sampleRateHz: Double = EEGSignalFilter.defaultSampleRateHz
    ) -> EEGQualityReport? {
        guard samples.count > 1 else { return nil }
        let processed = EEGSignalFilter.process(samples, sampleRateHz: sampleRateHz)
        let std = standardDeviation(processed)
        let p2p = percentile(processed, 97.5) - percentile(processed, 2.5)
        let flatline = std < flatlineStdRawUnits || p2p < flatlinePeakToPeakRawUnits
        let artifactFraction = artifactFractionInWindow(processed, hasValidFNIRS: hasValidFNIRS)
        let poorThreshold = hasValidFNIRS ? fnirsBackedPoorThresholdRawUnits : poorThresholdRawUnits
        let artifactPeakToPeak = hasValidFNIRS ? fnirsBackedArtifactPeakToPeakRawUnits : artifactPeakToPeakRawUnits
        let minimumCleanFraction = hasValidFNIRS
            ? fnirsBackedMinimumCleanWindowFraction
            : minimumCleanWindowFraction
        let level: SignalQualityLevel
        if flatline || artifactFraction > (1.0 - minimumCleanFraction) ||
            std > poorThreshold || p2p >= artifactPeakToPeak {
            level = .poor
        } else if std < excellentThresholdRawUnits {
            level = .excellent
        } else {
            level = .good
        }
        return EEGQualityReport(
            excellentThresholdRawUnits: excellentThresholdRawUnits,
            poorThresholdRawUnits: poorThreshold,
            channel: EEGChannelQuality(
                stdRawUnits: std,
                peakToPeakRawUnits: p2p,
                flatline: flatline,
                artifactFraction: artifactFraction,
                level: level
            )
        )
    }

    private static func artifactFractionInWindow(
        _ samples: [Double],
        hasValidFNIRS: Bool
    ) -> Double {
        let windowCount = samples.count / artifactSubwindowSize
        guard windowCount > 0 else { return 1.0 }
        let artifactStd = hasValidFNIRS ? fnirsBackedArtifactStdRawUnits : artifactStdRawUnits
        let artifactPeakToPeak = hasValidFNIRS
            ? fnirsBackedArtifactPeakToPeakRawUnits
            : artifactPeakToPeakRawUnits
        var rejected = 0
        for index in 0..<windowCount {
            let start = index * artifactSubwindowSize
            let segment = Array(samples[start..<(start + artifactSubwindowSize)])
            let std = standardDeviation(segment)
            let p2p = percentile(segment, 97.5) - percentile(segment, 2.5)
            if std < flatlineStdRawUnits || p2p < flatlinePeakToPeakRawUnits ||
                std > artifactStd || p2p >= artifactPeakToPeak {
                rejected += 1
            }
        }
        return 1.0 - Double(windowCount - rejected) / Double(windowCount)
    }

    private static func standardDeviation(_ x: [Double]) -> Double {
        guard !x.isEmpty else { return 0 }
        let mean = x.reduce(0, +) / Double(x.count)
        let variance = x.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(x.count)
        return variance.squareRoot()
    }

    private static func percentile(_ values: [Double], _ percentile: Double) -> Double {
        guard !values.isEmpty else { return 0.0 }
        let sorted = values.sorted()
        let position = (percentile / 100.0) * Double(sorted.count - 1)
        let lower = Int(position.rounded(.down))
        let upper = Int(position.rounded(.up))
        if lower == upper { return sorted[lower] }
        let weight = position - Double(lower)
        return sorted[lower] * (1.0 - weight) + sorted[upper] * weight
    }
}

/// A single biquad (second-order IIR) filter section, direct form I.
private struct QualityBiquad {
    let b0, b1, b2, a1, a2: Double

    /// RBJ Audio EQ Cookbook constant-0dB-peak-gain bandpass design.
    static func bandpass(fs: Double, f0: Double, q: Double) -> QualityBiquad {
        let w0 = 2.0 * Double.pi * f0 / fs
        let alpha = sin(w0) / (2.0 * q)
        let cosw0 = cos(w0)

        let a0 = 1.0 + alpha
        return QualityBiquad(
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
