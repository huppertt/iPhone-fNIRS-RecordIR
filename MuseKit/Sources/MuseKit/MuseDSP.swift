//
//  MuseDSP.swift
//  MuseKit
//
//  Small streaming DSP building blocks for the real-time EEG/fNIRS pipeline
//  (`MuseRealtimeProcessor`, `MuseRealtimeProcessing.swift`): causal (state-preserving) biquad
//  filters suitable for feeding one BLE-decoded sample at a time, plus a windowed real FFT (via
//  Accelerate) for short-duration EEG band-power estimation.
//
//  These are distinct from `MuseSignalQuality.swift`'s private `Biquad`, which is a one-shot,
//  whole-buffer forward/backward (`filtfilt`-style) filter used only for the 20s "Check
//  Signals" cardiac-band SCI estimate -- that one never needs to retain state across calls.
//

import Foundation
import Accelerate

/// A single causal (streaming) biquad (second-order IIR) filter section, direct form I, that
/// retains its state across calls so it can be fed one sample at a time as new BLE data
/// streams in.
public final class MuseStreamingBiquad {
    private let b0, b1, b2, a1, a2: Double
    private var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0

    private init(b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
        self.b0 = b0; self.b1 = b1; self.b2 = b2; self.a1 = a1; self.a2 = a2
    }

    /// RBJ Audio EQ Cookbook lowpass design (Butterworth Q = 1/sqrt(2) by default).
    public static func lowpass(fs: Double, cutoffHz: Double, q: Double = 0.7071067811865476) -> MuseStreamingBiquad {
        let w0 = 2.0 * Double.pi * cutoffHz / fs
        let alpha = sin(w0) / (2.0 * q)
        let cosw0 = cos(w0)
        let a0 = 1.0 + alpha
        return MuseStreamingBiquad(
            b0: ((1.0 - cosw0) / 2.0) / a0,
            b1: (1.0 - cosw0) / a0,
            b2: ((1.0 - cosw0) / 2.0) / a0,
            a1: (-2.0 * cosw0) / a0,
            a2: (1.0 - alpha) / a0
        )
    }

    /// RBJ Audio EQ Cookbook highpass design (Butterworth Q = 1/sqrt(2) by default).
    public static func highpass(fs: Double, cutoffHz: Double, q: Double = 0.7071067811865476) -> MuseStreamingBiquad {
        let w0 = 2.0 * Double.pi * cutoffHz / fs
        let alpha = sin(w0) / (2.0 * q)
        let cosw0 = cos(w0)
        let a0 = 1.0 + alpha
        return MuseStreamingBiquad(
            b0: ((1.0 + cosw0) / 2.0) / a0,
            b1: (-(1.0 + cosw0)) / a0,
            b2: ((1.0 + cosw0) / 2.0) / a0,
            a1: (-2.0 * cosw0) / a0,
            a2: (1.0 - alpha) / a0
        )
    }

    /// Filters one new sample, advancing the filter's internal state.
    @discardableResult
    public func process(_ x: Double) -> Double {
        let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1; x1 = x
        y2 = y1; y1 = y
        return y
    }

    /// Convenience batch application (still advances state across the whole array, in order) --
    /// used by `MuseFNIRSCalibrationEstimator` for its one-shot, whole-buffer noise-variance
    /// estimate (two passes, second on the time-reversed output, gives zero-phase filtering
    /// without needing a separate filter type).
    public func apply(to x: [Double]) -> [Double] {
        x.map { process($0) }
    }
}

/// Two cascaded biquad sections (4th-order overall): a highpass section followed by a lowpass
/// section. Used for the EEG 0.1-50Hz bandpass -- far more numerically stable at audio-style
/// sample rates than a single very-high-Q bandpass biquad would be for such a wide, low-frequency
/// band.
public final class MuseStreamingBandpass {
    private let highpassFilter: MuseStreamingBiquad
    private let lowpassFilter: MuseStreamingBiquad

    public init(fs: Double, lowCutoffHz: Double, highCutoffHz: Double) {
        highpassFilter = .highpass(fs: fs, cutoffHz: lowCutoffHz)
        lowpassFilter = .lowpass(fs: fs, cutoffHz: highCutoffHz)
    }

    @discardableResult
    public func process(_ x: Double) -> Double {
        lowpassFilter.process(highpassFilter.process(x))
    }
}

/// Computes a Hann-windowed real FFT power spectrum via Accelerate's `vDSP_fft_zripD`, and sums
/// bins into named frequency bands -- used for the EEG delta/theta/alpha/beta band-power
/// estimate in `MuseRealtimeProcessor`.
public final class MuseFFTBandPowerAnalyzer {
    private let log2n: vDSP_Length
    private let n: Int
    private let fftSetup: FFTSetupD
    private let window: [Double]
    private let fs: Double

    /// - Parameters:
    ///   - windowSize: number of samples per FFT (must be a power of 2).
    ///   - fs: sample rate (Hz) of the input signal.
    public init(windowSize: Int, fs: Double) {
        precondition(windowSize > 0 && (windowSize & (windowSize - 1)) == 0, "windowSize must be a power of 2")
        n = windowSize
        log2n = vDSP_Length(log2(Double(windowSize)))
        fftSetup = vDSP_create_fftsetupD(log2n, FFTRadix(kFFTRadix2))!
        var hann = [Double](repeating: 0, count: windowSize)
        vDSP_hann_windowD(&hann, vDSP_Length(windowSize), Int32(vDSP_HANN_NORM))
        window = hann
        self.fs = fs
    }

    deinit {
        vDSP_destroy_fftsetupD(fftSetup)
    }

    /// Returns summed power for each `(fmin, fmax)` band in `bands`, from the most recent `n`
    /// samples of `signal` (which must have at least `n` samples; only the last `n` are used).
    public func bandPowers(signal: [Double], bands: [(fmin: Double, fmax: Double)]) -> [Double] {
        precondition(signal.count >= n)
        let offset = signal.count - n
        var windowed = [Double](repeating: 0, count: n)
        vDSP_vmulD(Array(signal[offset...]), 1, window, 1, &windowed, 1, vDSP_Length(n))

        var realp = [Double](repeating: 0, count: n / 2)
        var imagp = [Double](repeating: 0, count: n / 2)
        var power = [Double](repeating: 0, count: n / 2)

        realp.withUnsafeMutableBufferPointer { realPtr in
            imagp.withUnsafeMutableBufferPointer { imagPtr in
                var split = DSPDoubleSplitComplex(realp: realPtr.baseAddress!, imagp: imagPtr.baseAddress!)
                windowed.withUnsafeBufferPointer { windowedPtr in
                    windowedPtr.baseAddress!.withMemoryRebound(to: DSPDoubleComplex.self, capacity: n / 2) { complexPtr in
                        vDSP_ctozD(complexPtr, 2, &split, 1, vDSP_Length(n / 2))
                    }
                }
                vDSP_fft_zripD(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmagsD(&split, 1, &power, 1, vDSP_Length(n / 2))
            }
        }

        let binHz = fs / Double(n)
        return bands.map { band in
            let loBin = max(0, Int((band.fmin / binHz).rounded()))
            let hiBin = min(n / 2 - 1, Int((band.fmax / binHz).rounded()))
            guard hiBin >= loBin else { return 0 }
            var sum = 0.0
            for bin in loBin...hiBin { sum += power[bin] }
            return sum
        }
    }
}
