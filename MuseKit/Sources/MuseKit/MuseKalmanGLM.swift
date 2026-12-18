//
//  MuseKalmanGLM.swift
//  MuseKit
//
//  Real-time two-stage (GLM + AR-prewhitening) recursive Kalman-filter regression, modeled on
//  the MATLAB nirs-toolbox `nirs.realtime.modules.KalmanGLM` / `nirs.realtime.util.KalmanARWLS`
//  algorithm (see `+nirs/+realtime/+modules/KalmanGLM.m` and `+nirs/+realtime/+util/
//  KalmanARWLS.m` in `~/Documents/GitHub/nirs-toolbox`): a recursive (online) general linear
//  model `Y = X*B + e` is fit per data channel, where the design matrix `X`'s task-event columns
//  are built by convolving the event design matrix (see `MuseRealtimeProcessor`'s
//  `tickEventRegressor`) with a canonical double-gamma hemodynamic response function, and the
//  measurement noise is whitened online by a recursively-updated AR(Pmax) model fit to the
//  GLM's own residual series (an AR-based iteratively-reweighted least squares approach). This
//  is a clean from-scratch reimplementation of the same two-stage concept -- matching Pmax, Q,
//  the robust bisquare re-weighting, and the `tstat = B / sqrt(diag(covB))` formula exactly --
//  rather than a byte-for-byte port, since a few of the MATLAB helper classes' internal buffer
//  shapes are ambiguous/inconsistent in the original source.
//
//  Design matrix X (identical for every one of the 12 channel models, per the task's design):
//    [HRF-convolved regressor per expected event name] + [hbo2_leftShort, hbr_leftShort,
//    hbo2_rightShort, hbr_rightShort] (short-separation fNIRS nuisance regressors, *not*
//    HRF-convolved) + [1] (constant/offset, always last -- matches `KalmanGLM`'s `X(:,end)=1`).
//
//  The short-separation regressors' and constant's coefficients are estimated (they're needed to
//  correctly model/whiten the data) but never reported -- only the task-event columns' beta/
//  tstat are of interest, per the task's design.
//
//  12 channel models are run per recording: HbO2/HbR for the two *long* fNIRS channels (the
//  short channels are only ever used as regressors, never modeled directly), and alpha/beta
//  (`.betaTotal`) band power for each of the 4 EEG electrodes.
//
//  Pmax (AR model order) is fixed at 8, matching `KalmanGLM.Pmax`'s default. Q (Kalman process
//  noise, applied uniformly to every model parameter) is exposed per-task via the JSON sidecar's
//  `"glm_Q"` field (default 0, matching `KalmanGLM.Q`'s default) -- see
//  `MuseTaskConfiguration.glmQ`.
//

import Foundation

// MARK: - Canonical HRF

/// Discretized canonical (double-gamma) hemodynamic response function, matching nirs-toolbox's
/// `nirs.design.basis.Canonical` with its default parameters (4s peak time, 16s undershoot time,
/// 1/6 undershoot ratio, 32s total duration), normalized so the kernel sums to 1 (matching
/// `Canonical.getImpulseResponse`'s `h = h / sum(h)`).
public enum MuseCanonicalHRF {
    public static func kernel(
        fs: Double,
        duration: Double = 32,
        peakTime: Double = 4,
        uShootTime: Double = 16,
        peakDisp: Double = 1,
        uShootDisp: Double = 1,
        ratio: Double = 1.0 / 6.0
    ) -> [Double] {
        guard fs > 0 else { return [1] }
        let dt = 1.0 / fs
        let count = Int((duration * fs).rounded()) + 1
        var samples: [Double] = []
        samples.reserveCapacity(count)
        var t = 0.0
        for _ in 0..<count {
            let term1 = pow(peakDisp, peakTime) * pow(t, peakTime - 1) * exp(-peakDisp * t) / tgamma(peakTime)
            let term2 = ratio * pow(uShootDisp, uShootTime) * pow(t, uShootTime - 1) * exp(-uShootDisp * t) / tgamma(uShootTime)
            samples.append(term1 - term2)
            t += dt
        }
        let total = samples.reduce(0, +)
        guard total != 0 else { return samples }
        return samples.map { $0 / total }
    }
}

/// Causal running convolution of a single event's 0/1 regressor time series with a fixed FIR
/// kernel (the canonical HRF), used to build each task-event column of the GLM design matrix.
/// Maintains its own most-recent-first history buffer sized to the kernel length; equivalent to
/// MATLAB's `filter(h, 1, s)` applied one new sample at a time.
public final class MuseHRFConvolver {
    private let kernel: [Double]
    private var history: [Double]

    public init(kernel: [Double]) {
        self.kernel = kernel
        history = [Double](repeating: 0, count: kernel.count)
    }

    /// Feeds one new raw event-regressor value and returns the convolved (HRF-smoothed) output
    /// for this same time point.
    public func step(_ value: Double) -> Double {
        history.removeLast()
        history.insert(value, at: 0)
        var sum = 0.0
        for i in 0..<kernel.count { sum += kernel[i] * history[i] }
        return sum
    }
}

// MARK: - Recursive (Kalman) linear model

/// A recursive linear-model (Kalman-filter) parameter estimator: `y = X*B + e`, updated one
/// sample at a time. Mirrors nirs-toolbox's `nirs.realtime.util.KalmanFilter`/
/// `RobustKalmanFilter`: process noise `Q` is applied uniformly (`Q*I`) to every parameter each
/// step, measurement noise is tracked with a running robust (MAD-like) scale estimate, and --
/// when `robust` is true -- outlying updates are down-weighted with a Tukey bisquare weight once
/// past a short burn-in period (matching `RobustKalmanFilter`'s `bisquare`/`tune = 4.685`).
/// `robust = false` reproduces the plain (non-robust) `KalmanFilter`, used for the AR model.
public final class MuseKalmanRLS {
    public let np: Int
    public var Q: Double
    public let robust: Bool
    public private(set) var B: [Double]
    public private(set) var P: [[Double]]
    public private(set) var E: Double = 0
    public private(set) var n: Int = 0

    private static let tune = 4.685
    private static let robustBurnIn = 40

    public init(np: Int, Q: Double, robust: Bool, initialB: [Double]? = nil, initialPDiagonal: Double = 100) {
        self.np = np
        self.Q = Q
        self.robust = robust
        B = initialB ?? [Double](repeating: 0, count: np)
        P = (0..<np).map { i in (0..<np).map { j in i == j ? initialPDiagonal : 0 } }
    }

    /// `B / sqrt(diagonal covariance)` -- a Wald-style t-statistic, matching `KalmanARWLS.tstat`.
    public var tstat: [Double] {
        (0..<np).map { i in P[i][i] > 0 ? B[i] / sqrt(P[i][i]) : 0 }
    }

    /// Updates the model with one new `(y, x)` observation, where `x` has `np` entries.
    public func update(y: Double, x: [Double]) {
        guard x.count == np else { return }
        n += 1

        let predicted = dot(x, B)
        let ehat = y - predicted
        E = E * Double(n - 1) / Double(n) + 1.253 * abs(ehat) / Double(n)

        // Prediction step (F=1, u=0 in the MATLAB signature): B unchanged, P += Q*I.
        for i in 0..<np { P[i][i] += Q }

        var w = 1.0
        if robust, n > Self.robustBurnIn, E > 0 {
            let xs = ehat / E
            w = abs(xs) < Self.tune ? (1 - (xs / Self.tune) * (xs / Self.tune)) : 0
        }

        let xw = x.map { $0 * w }
        let ehatw = w * ehat
        let Px = matVec(P, xw)
        let S = dot(xw, Px) + E * E
        guard S != 0 else { return }
        let K = Px.map { $0 / S }

        for i in 0..<np { B[i] += K[i] * ehatw }
        for i in 0..<np {
            for j in 0..<np { P[i][j] -= K[i] * Px[j] }
        }
    }

    private func dot(_ a: [Double], _ b: [Double]) -> Double {
        var s = 0.0
        for i in 0..<a.count { s += a[i] * b[i] }
        return s
    }

    private func matVec(_ m: [[Double]], _ v: [Double]) -> [Double] {
        (0..<m.count).map { row in dot(row < m.count ? m[row] : [], v) }
    }
}

// MARK: - GLM channel identifiers

/// The 12 channels the real-time GLM models: HbO2/HbR for the two *long* fNIRS channels (short
/// channels are only used as nuisance regressors, never modeled directly) and alpha/beta
/// (`.betaTotal`) band power for each of the 4 EEG electrodes.
public enum MuseGLMChannel: String, CaseIterable, Identifiable {
    case hboLeft, hbrLeft, hboRight, hbrRight
    case alphaAF7, alphaAF8, alphaTP9, alphaTP10
    case betaAF7, betaAF8, betaTP9, betaTP10

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .hboLeft: return "HbO2 (left)"
        case .hbrLeft: return "HbR (left)"
        case .hboRight: return "HbO2 (right)"
        case .hbrRight: return "HbR (right)"
        case .alphaAF7: return "Alpha AF7"
        case .alphaAF8: return "Alpha AF8"
        case .alphaTP9: return "Alpha TP9"
        case .alphaTP10: return "Alpha TP10"
        case .betaAF7: return "Beta AF7"
        case .betaAF8: return "Beta AF8"
        case .betaTP9: return "Beta TP9"
        case .betaTP10: return "Beta TP10"
        }
    }
}

/// One ~4Hz real-time GLM output tick: per-channel beta and t-statistic, one value per task
/// condition (`MuseTaskConfiguration.expectedEvents` entry).
public struct MuseGLMSample: MuseRealtimeTimestamped {
    public let time: Double
    /// `[channel: [conditionName: beta]]`
    public let beta: [MuseGLMChannel: [String: Double]]
    /// `[channel: [conditionName: tstat]]`
    public let tstat: [MuseGLMChannel: [String: Double]]
    /// This tick's HRF-convolved task-event design-matrix values, `[conditionName: value]` --
    /// the same for every channel (the design matrix `X` is shared). Used together with `tstat`
    /// to compute a real-time "brain activity" trace (`activity`) that -- unlike `beta`/`tstat`,
    /// which are running parameter estimates and don't go to zero between task blocks -- decays
    /// to zero once a block's HRF-convolved regressor does, since it reflects the *model's*
    /// current estimate of activity at this instant rather than the (always-nonzero) response
    /// magnitude parameter itself.
    public let designValues: [String: Double]

    /// `tstat * designValue` per channel per condition -- the model's current real-time estimate
    /// of "brain activity" (an activity-strength-weighted-by-significance trace), rather than
    /// the raw (constant, always-nonzero) `beta`/`tstat` parameter estimate. This is what
    /// `LiveNeuroFeedbackView`'s bar chart plots.
    public var activity: [MuseGLMChannel: [String: Double]] {
        var result: [MuseGLMChannel: [String: Double]] = [:]
        for (channel, conditions) in tstat {
            var channelActivity: [String: Double] = [:]
            for (name, value) in conditions {
                channelActivity[name] = value * (designValues[name] ?? 0)
            }
            result[channel] = channelActivity
        }
        return result
    }
}

// MARK: - Real-time GLM processor

/// Runs the 12-channel real-time GLM described in the file header. Fed the same ~4Hz fNIRS/EEG
/// samples as `MuseRealtimeProcessor`'s plotting callbacks and ticked by the same dedicated
/// wall-clock timer that drives `MuseRealtimeProcessor.tickEventRegressor(at:)` (see
/// `MuseCentralManager`'s wiring) -- only runs at all when the task has `expectedEvents`.
public final class MuseKalmanGLMProcessor {
    /// Fixed AR model order, matching nirs-toolbox's `KalmanGLM.Pmax` default of 8.
    public static let arModelOrder = 8

    public var onSample: ((MuseGLMSample) -> Void)?

    private var expectedEvents: [String] = []
    private var hrfConvolvers: [String: MuseHRFConvolver] = [:]

    private var designWidth: Int { expectedEvents.count + 4 + 1 } // events + 4 short-sep + constant

    private struct ChannelState {
        var model: MuseKalmanRLS
        var arModel: MuseKalmanRLS
        var yHistory: [Double] // most-recent-first, length Pmax
        var xHistory: [[Double]] // most-recent-first, length Pmax
        var residualHistory: [Double] // most-recent-first, length Pmax
    }
    private var channels: [MuseGLMChannel: ChannelState] = [:]

    private var latestFNIRS: MuseFNIRSRealtimeSample?
    private var latestEEG: MuseEEGBandPowerSample?

    public init() {}

    /// Resets all channel models for a new recording. `expectedEvents` sizes the task-condition
    /// portion of the design matrix; `Q` is the per-task Kalman process noise (from
    /// `MuseTaskConfiguration.glmQ`). No-ops (leaves `channels` empty) if there are no expected
    /// events, since a GLM needs at least one task-condition regressor to be meaningful.
    public func reset(expectedEvents: [String], Q: Double) {
        self.expectedEvents = expectedEvents
        latestFNIRS = nil
        latestEEG = nil

        let hrfKernel = MuseCanonicalHRF.kernel(fs: MuseRealtimeProcessor.outputRateHz)
        hrfConvolvers = Dictionary(uniqueKeysWithValues: expectedEvents.map { ($0, MuseHRFConvolver(kernel: hrfKernel)) })

        guard !expectedEvents.isEmpty else {
            channels = [:]
            return
        }

        let np = designWidth
        let arNp = Self.arModelOrder + 1
        channels = Dictionary(uniqueKeysWithValues: MuseGLMChannel.allCases.map { channel in
            var arInitialB = [Double](repeating: 0, count: arNp)
            if arNp > 1 { arInitialB[1] = 0.5 } // matches `KalmanAR`'s `kf.B(2) = 0.5` (1st AR lag).
            let state = ChannelState(
                model: MuseKalmanRLS(np: np, Q: Q, robust: true),
                arModel: MuseKalmanRLS(np: arNp, Q: 0, robust: false, initialB: arInitialB, initialPDiagonal: 10),
                yHistory: [Double](repeating: 0, count: Self.arModelOrder),
                xHistory: [[Double]](repeating: [Double](repeating: 0, count: np), count: Self.arModelOrder),
                residualHistory: [Double](repeating: 0, count: Self.arModelOrder)
            )
            return (channel, state)
        })
    }

    public func ingestFNIRS(_ sample: MuseFNIRSRealtimeSample) { latestFNIRS = sample }
    public func ingestEEG(_ sample: MuseEEGBandPowerSample) { latestEEG = sample }

    /// Runs one GLM update tick for all 12 channels using the latest cached fNIRS/EEG samples
    /// and `eventValues` (this tick's raw 0/1 event-regressor values, before HRF convolution --
    /// see `MuseRealtimeProcessor.tickEventRegressor(at:)`, called by the same timer immediately
    /// before this in `MuseCentralManager`). No-ops if there's no fNIRS sample yet (the short-
    /// separation regressors require it) or no expected events.
    public func tick(at time: Double, eventValues: [String: Double]) {
        guard !expectedEvents.isEmpty, !channels.isEmpty else { return }
        guard let fnirs = latestFNIRS else { return }
        guard let hboLS = fnirs.hbo2[.leftShort], let hbrLS = fnirs.hbr[.leftShort],
              let hboRS = fnirs.hbo2[.rightShort], let hbrRS = fnirs.hbr[.rightShort]
        else { return }

        var x: [Double] = []
        var designValues: [String: Double] = [:]
        for name in expectedEvents {
            let raw = eventValues[name] ?? 0
            let convolved = hrfConvolvers[name]?.step(raw) ?? raw
            x.append(convolved)
            designValues[name] = convolved
        }
        x.append(hboLS)
        x.append(hbrLS)
        x.append(hboRS)
        x.append(hbrRS)
        x.append(1.0)

        var beta: [MuseGLMChannel: [String: Double]] = [:]
        var tstat: [MuseGLMChannel: [String: Double]] = [:]

        for channel in MuseGLMChannel.allCases {
            guard let y = observedValue(for: channel, fnirs: fnirs, eeg: latestEEG) else { continue }
            guard var state = channels[channel] else { continue }
            updateChannel(&state, y: y, x: x)
            channels[channel] = state

            var channelBeta: [String: Double] = [:]
            var channelTstat: [String: Double] = [:]
            for (index, name) in expectedEvents.enumerated() {
                channelBeta[name] = state.model.B[index]
                channelTstat[name] = state.model.tstat[index]
            }
            beta[channel] = channelBeta
            tstat[channel] = channelTstat
        }

        guard !beta.isEmpty else { return }
        onSample?(MuseGLMSample(time: time, beta: beta, tstat: tstat, designValues: designValues))
    }

    private func observedValue(
        for channel: MuseGLMChannel,
        fnirs: MuseFNIRSRealtimeSample,
        eeg: MuseEEGBandPowerSample?
    ) -> Double? {
        switch channel {
        case .hboLeft: return fnirs.hbo2[.leftLong]
        case .hbrLeft: return fnirs.hbr[.leftLong]
        case .hboRight: return fnirs.hbo2[.rightLong]
        case .hbrRight: return fnirs.hbr[.rightLong]
        case .alphaAF7: return eeg?.power[.af7]?[.alpha]
        case .alphaAF8: return eeg?.power[.af8]?[.alpha]
        case .alphaTP9: return eeg?.power[.tp9]?[.alpha]
        case .alphaTP10: return eeg?.power[.tp10]?[.alpha]
        case .betaAF7: return eeg?.power[.af7]?[.betaTotal]
        case .betaAF8: return eeg?.power[.af8]?[.betaTotal]
        case .betaTP9: return eeg?.power[.tp9]?[.betaTotal]
        case .betaTP10: return eeg?.power[.tp10]?[.betaTotal]
        }
    }

    /// Applies one AR-prewhitened Kalman GLM update step, mirroring
    /// `nirs.realtime.util.KalmanARWLS.update`: whiten `y`/`x` with the current AR(Pmax)
    /// coefficients, update the GLM model with the whitened observation, then refit the AR model
    /// on the GLM's own (freshly re-estimated) residual series.
    private func updateChannel(_ state: inout ChannelState, y: Double, x: [Double]) {
        let arCoeffs = Array(state.arModel.B.dropFirst()) // a1...aPmax (drop the intercept a0).

        // Whitening filter f = [1, -a1, ..., -aPmax] applied to [current; history].
        var yf = y
        var xf = x
        for (lag, a) in arCoeffs.enumerated() {
            yf -= a * state.yHistory[lag]
            for j in 0..<xf.count { xf[j] -= a * state.xHistory[lag][j] }
        }

        state.model.update(y: yf, x: xf)

        // Residual using the just-updated model, feeds the AR fit.
        var predicted = 0.0
        for j in 0..<x.count { predicted += x[j] * state.model.B[j] }
        let residual = y - predicted

        var arX = [1.0]
        arX.append(contentsOf: state.residualHistory)
        state.arModel.update(y: residual, x: arX)

        state.yHistory.removeLast()
        state.yHistory.insert(y, at: 0)
        state.xHistory.removeLast()
        state.xHistory.insert(x, at: 0)
        state.residualHistory.removeLast()
        state.residualHistory.insert(residual, at: 0)
    }
}
