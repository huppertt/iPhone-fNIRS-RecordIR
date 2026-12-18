import Foundation
import SwiftUI
import MendiSereniBrainKit

enum TaskGLMModality: String, Codable {
    case fnirs
    case eeg
}

struct TaskGLMEstimate: Codable, Identifiable {
    let modality: TaskGLMModality
    let channel: String
    let region: String
    let measure: String
    let beta: Double
    let tStatistic: Double
    let pValue: Double
    let degreesOfFreedom: Int
    let sampleCount: Int
    let arOrder: Int

    var id: String { "\(modality.rawValue)-\(channel)-\(measure)" }
}

struct TaskGLMAnalysis: Codable {
    let method: String
    let basisFunction: String
    let completedAt: Date
    let estimates: [TaskGLMEstimate]
    let fnirsJointEstimates: [TaskGLMJointEstimate]?
    let warnings: [String]
}

struct TaskGLMJointEstimate: Codable, Identifiable {
    let region: String
    let tSquared: Double
    let pValue: Double
    let degreesOfFreedom: Int
    let sampleCount: Int
    let betaHbO2: Double
    let betaHbR: Double

    var id: String { region }
}

struct TaskGLMSignalSeries {
    let channel: String
    let region: String
    let measure: String
    let times: [Double]
    let values: [Double]
    let sampleRateHz: Double
}

/// Estimates task-related fNIRS and EEG activity from recorded samples and task phase events.
///
/// The task regressor is a phase-timing boxcar convolved with the canonical HRF. Fits use
/// AR-IRLS; fNIRS short-separation time courses are nuisance regressors when available.
enum TaskGLMAnalyzer {
    private static let outputRateHz = 4.0
    private static let maximumAROrder = 30
    private static let hrfSigmaSeconds = 3.0
    private static let hrfDurationSeconds = 3.0
    private static let huberTuningConstant = 1.345

    static func analyze(
        device: CaptureDevice,
        phases: [GoNoGoPhaseEvent],
        recordingStartOffset: TimeInterval,
        duration: TimeInterval,
        fnirsSignals: [TaskGLMSignalSeries],
        shortSignals: [TaskGLMSignalSeries],
        eegSignals: [TaskGLMSignalSeries]
    ) throws -> TaskGLMAnalysis {
        var estimates: [TaskGLMEstimate] = []
        var fnirsFitsByRegion: [String: [String: GLMFit]] = [:]
        var fnirsJointEstimates: [TaskGLMJointEstimate] = []
        var warnings: [String] = []
        let hasShortChannels = !shortSignals.isEmpty
        let taskPhases = phases.filter { $0.phase.caseInsensitiveCompare("active") == .orderedSame }
        guard !taskPhases.isEmpty else {
            throw AnalysisError.invalidTask("The task did not contain any recorded active blocks.")
        }

        if device.includesFNIRS {
            guard !fnirsSignals.isEmpty else {
                throw AnalysisError.invalidRecording("The fNIRS recording did not contain any long-separation channels.")
            }
            let times = uniformTimes(duration: duration, rate: outputRateHz)
            guard times.count > 8 else {
                throw AnalysisError.invalidRecording("The fNIRS recording is too short for task analysis.")
            }
            let taskRegressor = makeTaskRegressor(times: times, phases: taskPhases, rate: outputRateHz)

            for signal in fnirsSignals {
                let values = resample(signal, at: times, recordingStartOffset: recordingStartOffset)
                guard values.count == times.count, values.allSatisfy(\.isFinite) else {
                    warnings.append("\(signal.channel) \(signal.measure) was excluded because its fNIRS samples were incomplete.")
                    continue
                }
                var regressors = [taskRegressor]
                if hasShortChannels {
                    let matchingShort = shortSignals
                        .filter { $0.measure == signal.measure }
                        .min { shortDistance($0.region, from: signal.region) < shortDistance($1.region, from: signal.region) }
                    if let matchingShort {
                        regressors.append(
                            standardized(
                                resample(matchingShort, at: times, recordingStartOffset: recordingStartOffset)
                            )
                        )
                    } else {
                        warnings.append("\(signal.channel) \(signal.measure) had no matching short-separation regressor.")
                    }
                }
                regressors.append(Array(repeating: 1, count: times.count))
                let fit = try fitARIRLS(response: values, regressors: regressors)
                if signal.measure == "HbO2" || signal.measure == "HbR" {
                    fnirsFitsByRegion[signal.region, default: [:]][signal.measure] = fit
                }
                estimates.append(
                    TaskGLMEstimate(
                        modality: .fnirs,
                        channel: signal.channel,
                        region: signal.region,
                        measure: signal.measure,
                        beta: fit.beta,
                        tStatistic: fit.tStatistic,
                        pValue: fit.pValue,
                        degreesOfFreedom: fit.degreesOfFreedom,
                        sampleCount: times.count,
                        arOrder: fit.arOrder
                    )
                )
            }
            for region in ["left", "right"] {
                guard let regionFits = fnirsFitsByRegion[region],
                      let hboFit = regionFits["HbO2"],
                      let hbrFit = regionFits["HbR"],
                      let crossCovariance = robustCrossCovariance(hboFit, hbrFit)
                else {
                    warnings.append("\(region.capitalized) fNIRS HbO₂/HbR covariance was unavailable; no joint activation statistic was produced.")
                    continue
                }
                let determinant = hboFit.taskVariance * hbrFit.taskVariance - crossCovariance * crossCovariance
                guard determinant.isFinite, determinant > 1e-24 else {
                    warnings.append("\(region.capitalized) fNIRS joint covariance was singular; no joint activation statistic was produced.")
                    continue
                }
                let tSquared = (
                    hbrFit.taskVariance * hboFit.beta * hboFit.beta
                        - 2 * crossCovariance * hboFit.beta * hbrFit.beta
                        + hboFit.taskVariance * hbrFit.beta * hbrFit.beta
                ) / determinant
                guard tSquared.isFinite, tSquared >= 0 else {
                    warnings.append("\(region.capitalized) fNIRS joint activation statistic was not finite.")
                    continue
                }
                fnirsJointEstimates.append(
                    TaskGLMJointEstimate(
                        region: region,
                        tSquared: tSquared,
                        pValue: exp(-tSquared / 2),
                        degreesOfFreedom: min(hboFit.degreesOfFreedom, hbrFit.degreesOfFreedom),
                        sampleCount: min(hboFit.sampleCount, hbrFit.sampleCount),
                        betaHbO2: hboFit.beta,
                        betaHbR: hbrFit.beta
                    )
                )
            }
        }

        if device.includesEEG {
            guard !eegSignals.isEmpty else {
                throw AnalysisError.invalidRecording("The EEG recording did not contain any recognized electrodes.")
            }
            for signal in eegSignals {
                for band in bandPowerTimeCourses(signal, recordingStartOffset: recordingStartOffset) {
                    let taskSamples = zip(band.times, band.values).filter {
                        $0.0 >= 0 && $0.0 <= duration
                    }
                    let bandTimes = taskSamples.map(\.0)
                    let bandValues = taskSamples.map(\.1)
                    guard bandValues.count > 8 else { continue }
                    let taskRegressor = makeTaskRegressor(
                        times: bandTimes,
                        phases: taskPhases,
                        rate: band.sampleRateHz
                    )
                    var regressors = [taskRegressor]
                    if hasShortChannels {
                        for shortSignal in shortSignals {
                            let values = bandTimes.map { time in
                                interpolate(
                                    shortSignal,
                                    at: time,
                                    recordingStartOffset: recordingStartOffset
                                ) ?? .nan
                            }
                            regressors.append(standardized(values))
                        }
                    }
                    regressors.append(Array(repeating: 1, count: bandValues.count))
                    let fit = try fitARIRLS(response: bandValues, regressors: regressors)
                    estimates.append(
                        TaskGLMEstimate(
                            modality: .eeg,
                            channel: signal.channel,
                            region: signal.region,
                            measure: band.measure,
                            beta: fit.beta,
                            tStatistic: fit.tStatistic,
                            pValue: fit.pValue,
                            degreesOfFreedom: fit.degreesOfFreedom,
                            sampleCount: bandValues.count,
                            arOrder: fit.arOrder
                        )
                    )
                }
            }
        }

        if device.includesFNIRS {
            let expected = 4
            let actual = estimates.filter { $0.modality == .fnirs }.count
            if actual < expected {
                warnings.append("fNIRS task GLM produced \(actual) of \(expected) expected long-channel HbO₂/HbR estimates.")
            }
        }
        if device.includesEEG {
            let expected = eegSignals.count * 2
            let actual = estimates.filter { $0.modality == .eeg }.count
            if actual < expected {
                warnings.append("EEG task GLM produced \(actual) of \(expected) expected electrode alpha/beta estimates; rejected or missing windows may be responsible.")
            }
        }
        if !hasShortChannels, device.includesFNIRS || device.includesEEG {
            warnings.append(
                device.includesFNIRS
                    ? "No fNIRS short-separation channels were available for nuisance regression."
                    : "No fNIRS data were recorded, so short-separation regressors could not be added to the EEG model."
            )
        }
        guard !estimates.isEmpty else {
            throw AnalysisError.invalidRecording("No usable channel time-courses were available for task GLM fitting.")
        }
        return TaskGLMAnalysis(
            method: "AR-IRLS with Huber weights and BIC-selected autoregressive prewhitening (maximum order 30)",
            basisFunction: "pyNIRS toolbox Gamma HRF (tau 0 s, sigma 3 s, T 3 s)",
            completedAt: .now,
            estimates: estimates,
            fnirsJointEstimates: fnirsJointEstimates,
            warnings: warnings
        )
    }

    private static func uniformTimes(duration: TimeInterval, rate: Double) -> [Double] {
        guard duration > 0, rate > 0 else { return [] }
        return (0...Int((duration * rate).rounded(.down))).map { Double($0) / rate }
    }

    private static func makeTaskRegressor(
        times: [Double],
        phases: [GoNoGoPhaseEvent],
        rate: Double
    ) -> [Double] {
        guard !times.isEmpty, rate > 0 else { return [] }
        let boxcar = times.map { time in
            phases.contains {
                time >= $0.startSeconds && time < $0.startSeconds + $0.durationSeconds
            } ? 1.0 : 0.0
        }
        let hrfCount = max(1, Int(ceil((4.1 * hrfSigmaSeconds + hrfDurationSeconds) * rate)))
        var hrf = (0..<hrfCount).map { index -> Double in
            let normalizedTime = Double(index) / rate / hrfSigmaSeconds
            let squared = normalizedTime * normalizedTime
            return squared * exp(-squared)
        }
        let width = max(1, Int(hrfDurationSeconds * rate))
        var convolvedHRF = [Double](repeating: 0, count: hrf.count)
        for index in hrf.indices {
            let start = max(0, index - width + 1)
            convolvedHRF[index] = hrf[start...index].reduce(0, +) / Double(width)
        }
        hrf = convolvedHRF
        guard let hrfMaximum = hrf.max(), hrfMaximum > 0 else { return boxcar }
        hrf = hrf.map { $0 / hrfMaximum }

        var regressor = [Double](repeating: 0, count: boxcar.count)
        for sample in boxcar.indices {
            let kernelCount = min(sample + 1, hrf.count)
            for lag in 0..<kernelCount {
                regressor[sample] += boxcar[sample - lag] * hrf[lag]
            }
        }
        guard let maximum = regressor.max(), maximum > 0 else { return regressor }
        return regressor.map { $0 / maximum }
    }

    private static func resample(
        _ signal: TaskGLMSignalSeries,
        at times: [Double],
        recordingStartOffset: TimeInterval
    ) -> [Double] {
        guard signal.times.count == signal.values.count else {
            return Array(repeating: .nan, count: times.count)
        }
        return times.map { time in
            let center = time + recordingStartOffset
            let halfWindow = 0.5 / outputRateHz
            let lowerBound = center - halfWindow
            let upperBound = center + halfWindow
            var index = signal.times.partitioningIndex { $0 >= lowerBound }
            var sum = 0.0
            var count = 0
            while index < signal.times.count, signal.times[index] <= upperBound {
                let value = signal.values[index]
                if value.isFinite {
                    sum += value
                    count += 1
                }
                index = signal.times.index(after: index)
            }
            if count > 0 {
                return sum / Double(count)
            }
            return interpolate(signal, at: time, recordingStartOffset: recordingStartOffset) ?? .nan
        }
    }

    private static func interpolate(
        _ signal: TaskGLMSignalSeries,
        at time: Double,
        recordingStartOffset: TimeInterval
    ) -> Double? {
        guard signal.times.count == signal.values.count, !signal.times.isEmpty else { return nil }
        let target = time + recordingStartOffset
        let relativeTimes = signal.times
        guard let first = relativeTimes.first, let last = relativeTimes.last
        else { return nil }
        if target < first {
            return first - target <= 1 ? signal.values.first : nil
        }
        if target > last {
            return target - last <= 1 ? signal.values.last : nil
        }
        var upper = relativeTimes.partitioningIndex { $0 >= target }
        upper = min(max(upper, 0), relativeTimes.count - 1)
        if relativeTimes[upper] == target { return signal.values[upper] }
        guard upper > 0 else { return signal.values[upper] }
        let lower = upper - 1
        let interval = relativeTimes[upper] - relativeTimes[lower]
        guard interval > 0 else { return signal.values[lower] }
        let fraction = (target - relativeTimes[lower]) / interval
        return signal.values[lower] * (1 - fraction) + signal.values[upper] * fraction
    }

    private static func shortDistance(_ shortRegion: String, from longRegion: String) -> Int {
        shortRegion.caseInsensitiveCompare(longRegion) == .orderedSame ? 0 : 1
    }

    private static func standardized(_ values: [Double]) -> [Double] {
        guard !values.isEmpty, values.allSatisfy(\.isFinite) else { return values }
        let mean = values.reduce(0, +) / Double(values.count)
        let scale = sqrt(values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count))
        guard scale.isFinite, scale > 1e-12 else { return Array(repeating: 0, count: values.count) }
        return values.map { ($0 - mean) / scale }
    }

    private static func bandPowerTimeCourses(
        _ signal: TaskGLMSignalSeries,
        recordingStartOffset: TimeInterval
    ) -> [(measure: String, times: [Double], values: [Double], sampleRateHz: Double)] {
        let sampleRate = signal.sampleRateHz
        let windowSize = Int((sampleRate * 2).rounded())
        let hopSize = max(1, Int((sampleRate * 0.5).rounded()))
        guard sampleRate >= 64, windowSize >= 128, signal.values.count >= windowSize else { return [] }
        let outlierDeviationFloor = signal.measure == "rawMuse" ? 100.0 : 10_000.0
        let analysisValues = EEGSignalFilter.process(
            signal.values,
            sampleRateHz: sampleRate,
            outlierDeviationFloor: outlierDeviationFloor
        )
        var alphaTimes: [Double] = []
        var betaTimes: [Double] = []
        var alphaValues: [Double] = []
        var betaValues: [Double] = []

        for start in stride(from: 0, through: analysisValues.count - windowSize, by: hopSize) {
            let rawSegment = Array(signal.values[start..<(start + windowSize)])
            guard usableEEGWindow(rawSegment, usesMicrovolts: signal.measure == "rawMuse") else { continue }
            let segment = Array(analysisValues[start..<(start + windowSize)])
            let mean = segment.reduce(0, +) / Double(segment.count)
            let tapered = segment.indices.map { index in
                (segment[index] - mean) * (0.5 - 0.5 * cos(2 * .pi * Double(index) / Double(segment.count - 1)))
            }
            var alpha = 0.0
            var beta = 0.0
            for bin in 1...(windowSize / 2) {
                let frequency = Double(bin) * sampleRate / Double(windowSize)
                let power = goertzelPower(tapered, frequency: frequency, sampleRate: sampleRate)
                    / Double(windowSize * windowSize)
                if (8..<13).contains(frequency) { alpha += power }
                if (13...30).contains(frequency) { beta += power }
            }
            let firstSampleTime = signal.times.first ?? 0
            let centerTime = firstSampleTime + (Double(start) + Double(windowSize) / 2) / sampleRate
            let offset = centerTime - recordingStartOffset
            if alpha.isFinite, alpha > 0 {
                alphaTimes.append(offset)
                alphaValues.append(alpha)
            }
            if beta.isFinite, beta > 0 {
                betaTimes.append(offset)
                betaValues.append(beta)
            }
        }
        return [
            ("Alpha", alphaTimes, alphaValues, sampleRate / Double(hopSize)),
            ("Beta", betaTimes, betaValues, sampleRate / Double(hopSize)),
        ]
    }

    private static func usableEEGWindow(_ values: [Double], usesMicrovolts: Bool) -> Bool {
        guard values.allSatisfy(\.isFinite), !values.isEmpty else { return false }
        let sorted = values.sorted()
        let low = sorted[Int(Double(sorted.count - 1) * 0.025)]
        let high = sorted[Int(Double(sorted.count - 1) * 0.975)]
        let mean = values.reduce(0, +) / Double(values.count)
        let standardDeviation = sqrt(values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count))
        let peakToPeak = high - low
        if usesMicrovolts {
            return standardDeviation >= 0.2 && standardDeviation < 50
                && peakToPeak >= 1 && peakToPeak < 150
                && (values.map(abs).max() ?? .infinity) < 250
        }
        return standardDeviation >= 10 && standardDeviation < 2_000
            && peakToPeak >= 32 && peakToPeak < 10_000
    }

    private static func goertzelPower(_ signal: [Double], frequency: Double, sampleRate: Double) -> Double {
        let coefficient = 2 * cos(2 * .pi * frequency / sampleRate)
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

    private static func fitARIRLS(response: [Double], regressors: [[Double]]) throws -> GLMFit {
        guard regressors.count >= 2,
              regressors.allSatisfy({ $0.count == response.count }),
              response.count > regressors.count + 30,
              response.allSatisfy(\.isFinite)
        else {
            throw AnalysisError.invalidRecording("A signal time-course was too short or contained non-finite values.")
        }

        var beta = try weightedLeastSquares(response: response, regressors: regressors, weights: nil)
        var residuals = subtract(response, projected: regressors, beta: beta)
        var whitenedResponse = response
        var whitenedRegressors = regressors
        var selectedOrder = 0
        for _ in 0..<4 {
            let ar = selectARCoefficients(residuals, maximumOrder: maximumAROrder)
            selectedOrder = ar.count
            whitenedResponse = whiten(response, coefficients: ar)
            whitenedRegressors = regressors.map { whiten($0, coefficients: ar) }
            beta = try huberRegression(response: whitenedResponse, regressors: whitenedRegressors)
            residuals = subtract(response, projected: regressors, beta: beta)
        }

        let finalResiduals = subtract(whitenedResponse, projected: whitenedRegressors, beta: beta)
        let covariance = try robustCovariance(
            residuals: finalResiduals,
            regressors: whitenedRegressors,
            betaIndex: 0
        )
        let degreesOfFreedom = max(1, response.count - regressors.count)
        let standardError = sqrt(max(0, covariance.variance))
        guard standardError.isFinite, standardError > 0 else {
            throw AnalysisError.invalidRecording("The task beta could not be assigned a finite standard error.")
        }
        let tStatistic = beta[0] / standardError
        return GLMFit(
            beta: beta[0],
            tStatistic: tStatistic,
            pValue: studentTwoSidedP(t: tStatistic, degreesOfFreedom: degreesOfFreedom),
            degreesOfFreedom: degreesOfFreedom,
            arOrder: selectedOrder,
            sampleCount: response.count,
            taskVariance: covariance.variance,
            robustScale: covariance.scale,
            psi: covariance.psi,
            taskBreadRow: covariance.breadInverse[0],
            whitenedRegressors: whitenedRegressors
        )
    }

    private static func robustCrossCovariance(_ lhs: GLMFit, _ rhs: GLMFit) -> Double? {
        guard lhs.sampleCount == rhs.sampleCount,
              lhs.whitenedRegressors.count == rhs.whitenedRegressors.count,
              lhs.psi.count == rhs.psi.count,
              lhs.taskBreadRow.count == rhs.taskBreadRow.count
        else {
            return nil
        }
        let columns = lhs.whitenedRegressors.count
        var crossMeat = Array(repeating: Array(repeating: 0.0, count: columns), count: columns)
        for row in 0..<lhs.sampleCount {
            let scoreProduct = lhs.psi[row] * rhs.psi[row]
            for first in 0..<columns {
                for second in 0..<columns {
                    crossMeat[first][second] += scoreProduct
                        * lhs.whitenedRegressors[first][row]
                        * rhs.whitenedRegressors[second][row]
                }
            }
        }
        let value = lhs.robustScale * rhs.robustScale
            * (0..<columns).reduce(0.0) { firstSum, first in
                firstSum + (0..<columns).reduce(0.0) { secondSum, second in
                    secondSum + lhs.taskBreadRow[first]
                        * crossMeat[first][second]
                        * rhs.taskBreadRow[second]
                }
            }
        return value.isFinite ? value : nil
    }

    private static func huberRegression(response: [Double], regressors: [[Double]]) throws -> [Double] {
        var weights = Array(repeating: 1.0, count: response.count)
        var beta = try weightedLeastSquares(response: response, regressors: regressors, weights: weights)
        for _ in 0..<50 {
            let residuals = subtract(response, projected: regressors, beta: beta)
            let scale = robustScale(residuals)
            guard scale > 1e-12 else { break }
            weights = residuals.map { value in
                let standardizedResidual = abs(value / scale)
                return standardizedResidual <= huberTuningConstant
                    ? 1
                    : huberTuningConstant / standardizedResidual
            }
            let updated = try weightedLeastSquares(response: response, regressors: regressors, weights: weights)
            let change = zip(updated, beta).map { abs($0 - $1) }.max() ?? 0
            beta = updated
            if change < 1e-8 { break }
        }
        return beta
    }

    private static func weightedLeastSquares(
        response: [Double],
        regressors: [[Double]],
        weights: [Double]?
    ) throws -> [Double] {
        guard response.allSatisfy(\.isFinite),
              regressors.allSatisfy({ $0.allSatisfy(\.isFinite) }),
              weights?.allSatisfy(\.isFinite) ?? true
        else {
            throw AnalysisError.invalidRecording("The task design matrix or signal contains non-finite samples.")
        }
        let count = response.count
        let columns = regressors.count
        var gram = Array(repeating: Array(repeating: 0.0, count: columns), count: columns)
        var right = Array(repeating: 0.0, count: columns)
        for row in 0..<count {
            let weight = weights?[row] ?? 1
            for first in 0..<columns {
                right[first] += weight * regressors[first][row] * response[row]
                for second in first..<columns {
                    gram[first][second] += weight * regressors[first][row] * regressors[second][row]
                }
            }
        }
        for first in 0..<columns {
            for second in 0..<first {
                gram[first][second] = gram[second][first]
            }
        }
        return try solve(gram, right)
    }

    private static func robustCovariance(
        residuals: [Double],
        regressors: [[Double]],
        betaIndex: Int
    ) throws -> (
        variance: Double,
        matrix: [[Double]],
        scale: Double,
        psi: [Double],
        breadInverse: [[Double]]
    ) {
        let scale = robustScale(residuals)
        guard scale > 1e-12 else {
            throw AnalysisError.invalidRecording("The residual variance is too small for a task t-test.")
        }
        let columns = regressors.count
        var bread = Array(repeating: Array(repeating: 0.0, count: columns), count: columns)
        var meat = bread
        var psiValues = Array(repeating: 0.0, count: residuals.count)
        for row in residuals.indices {
            let standardizedResidual = residuals[row] / scale
            let psi = min(huberTuningConstant, max(-huberTuningConstant, standardizedResidual))
            psiValues[row] = psi
            let derivative = abs(standardizedResidual) <= huberTuningConstant ? 1.0 : 0.0
            for first in 0..<columns {
                for second in 0..<columns {
                    let product = regressors[first][row] * regressors[second][row]
                    bread[first][second] += derivative * product
                    meat[first][second] += psi * psi * product
                }
            }
        }
        let breadInverse = try invert(bread)
        let covariance = multiply(multiply(breadInverse, meat), breadInverse)
            .map { row in row.map { $0 * scale * scale } }
        return (covariance[betaIndex][betaIndex], covariance, scale, psiValues, breadInverse)
    }

    private static func selectARCoefficients(_ residuals: [Double], maximumOrder: Int) -> [Double] {
        guard residuals.count > 3 else { return [] }
        let mean = residuals.reduce(0, +) / Double(residuals.count)
        let centered = residuals.map { $0 - mean }
        var previousBIC = Double.infinity
        var bestCoefficients: [Double] = []
        for order in 0...min(maximumOrder, residuals.count / 10) {
            guard let fit = try? autoregressiveFit(centered, order: order) else { break }
            let count = Double(centered.count - order)
            let bic = count * log(max(fit.rss / count, 1e-24))
                + Double(order + 1) * log(count)
            if bic > previousBIC { break }
            previousBIC = bic
            bestCoefficients = fit.coefficients
        }
        return bestCoefficients
    }

    private static func autoregressiveFit(
        _ values: [Double],
        order: Int
    ) throws -> (coefficients: [Double], rss: Double) {
        guard order > 0 else {
            let mean = values.reduce(0, +) / Double(values.count)
            let rss = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) }
            return ([], rss)
        }
        let count = values.count - order
        var regressors = [[Double]](repeating: Array(repeating: 1, count: count), count: order + 1)
        var response = Array(repeating: 0.0, count: count)
        for row in 0..<count {
            let sample = row + order
            response[row] = values[sample]
            for lag in 1...order {
                regressors[lag][row] = values[sample - lag]
            }
        }
        let coefficients = try weightedLeastSquares(response: response, regressors: regressors, weights: nil)
        let rss = zip(response, subtract(response, projected: regressors, beta: coefficients))
            .reduce(0) { $0 + $1.1 * $1.1 }
        return (Array(coefficients.dropFirst()), rss)
    }

    private static func whiten(_ values: [Double], coefficients: [Double]) -> [Double] {
        guard !values.isEmpty, !coefficients.isEmpty else { return values }
        let initialValue = values[0]
        return values.indices.map { index in
            var filtered = values[index] - initialValue
            for lag in coefficients.indices where index > lag {
                filtered -= coefficients[lag] * (values[index - lag - 1] - initialValue)
            }
            return filtered + initialValue
        }
    }

    private static func subtract(
        _ response: [Double],
        projected regressors: [[Double]],
        beta: [Double]
    ) -> [Double] {
        response.indices.map { row in
            response[row] - regressors.indices.reduce(0) { $0 + regressors[$1][row] * beta[$1] }
        }
    }

    private static func solve(_ matrix: [[Double]], _ vector: [Double]) throws -> [Double] {
        var a = matrix
        var b = vector
        let size = b.count
        let scale = matrix.flatMap { $0 }.map(abs).max() ?? 0
        guard scale.isFinite, scale > 0 else {
            throw AnalysisError.singularDesign("The task design matrix is singular.")
        }
        for pivot in 0..<size {
            let bestRow = (pivot..<size).max { abs(a[$0][pivot]) < abs(a[$1][pivot]) } ?? pivot
            guard abs(a[bestRow][pivot]) > scale * 1e-12 else {
                throw AnalysisError.singularDesign("The task design matrix contains collinear regressors.")
            }
            if bestRow != pivot {
                a.swapAt(bestRow, pivot)
                b.swapAt(bestRow, pivot)
            }
            for row in (pivot + 1)..<size {
                let factor = a[row][pivot] / a[pivot][pivot]
                for column in pivot..<size {
                    a[row][column] -= factor * a[pivot][column]
                }
                b[row] -= factor * b[pivot]
            }
        }
        var solution = Array(repeating: 0.0, count: size)
        for row in (0..<size).reversed() {
            let known = ((row + 1)..<size).reduce(0.0) { $0 + a[row][$1] * solution[$1] }
            solution[row] = (b[row] - known) / a[row][row]
        }
        return solution
    }

    private static func invert(_ matrix: [[Double]]) throws -> [[Double]] {
        let size = matrix.count
        var inverse = Array(repeating: Array(repeating: 0.0, count: size), count: size)
        for column in 0..<size {
            var basis = Array(repeating: 0.0, count: size)
            basis[column] = 1
            let result = try solve(matrix, basis)
            for row in 0..<size {
                inverse[row][column] = result[row]
            }
        }
        return inverse
    }

    private static func multiply(_ lhs: [[Double]], _ rhs: [[Double]]) -> [[Double]] {
        let rows = lhs.count
        let columns = rhs.first?.count ?? 0
        let shared = rhs.count
        return (0..<rows).map { row in
            (0..<columns).map { column in
                (0..<shared).reduce(0) { $0 + lhs[row][$1] * rhs[$1][column] }
            }
        }
    }

    private static func robustScale(_ values: [Double]) -> Double {
        let center = median(values)
        let deviations = values.map { abs($0 - center) }
        return median(deviations) / 0.6744897501960817
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2)
            ? (sorted[middle - 1] + sorted[middle]) / 2
            : sorted[middle]
    }

    private static func studentTwoSidedP(t: Double, degreesOfFreedom: Int) -> Double {
        let df = Double(max(1, degreesOfFreedom))
        let x = df / (df + t * t)
        return min(1, max(0, regularizedIncompleteBeta(x, df / 2, 0.5)))
    }

    private static func regularizedIncompleteBeta(_ x: Double, _ a: Double, _ b: Double) -> Double {
        guard x > 0 else { return 0 }
        guard x < 1 else { return 1 }
        let factor = exp(logGamma(a + b) - logGamma(a) - logGamma(b)
            + a * log(x) + b * log1p(-x))
        if x < (a + 1) / (a + b + 2) {
            return factor * betaContinuedFraction(a, b, x) / a
        }
        return 1 - factor * betaContinuedFraction(b, a, 1 - x) / b
    }

    private static func betaContinuedFraction(_ a: Double, _ b: Double, _ x: Double) -> Double {
        let tiny = 1e-300
        let epsilon = 3e-14
        let qab = a + b
        let qap = a + 1
        let qam = a - 1
        var c = 1.0
        var d = 1 - qab * x / qap
        if abs(d) < tiny { d = tiny }
        d = 1 / d
        var result = d
        for m in 1...200 {
            let mDouble = Double(m)
            let m2 = 2 * mDouble
            var coefficient = mDouble * (b - mDouble) * x / ((qam + m2) * (a + m2))
            d = 1 + coefficient * d
            if abs(d) < tiny { d = tiny }
            c = 1 + coefficient / c
            if abs(c) < tiny { c = tiny }
            d = 1 / d
            result *= d * c
            coefficient = -(a + mDouble) * (qab + mDouble) * x / ((a + m2) * (qap + m2))
            d = 1 + coefficient * d
            if abs(d) < tiny { d = tiny }
            c = 1 + coefficient / c
            if abs(c) < tiny { c = tiny }
            d = 1 / d
            let delta = d * c
            result *= delta
            if abs(delta - 1) < epsilon { break }
        }
        return result
    }

    private static func logGamma(_ value: Double) -> Double {
        let coefficients = [
            676.5203681218851, -1259.1392167224028, 771.32342877765313,
            -176.61502916214059, 12.507343278686905, -0.13857109526572012,
            9.9843695780195716e-6, 1.5056327351493116e-7,
        ]
        if value < 0.5 {
            return log(Double.pi) - log(sin(Double.pi * value)) - logGamma(1 - value)
        }
        let shifted = value - 1
        var sum = 0.99999999999980993
        for (index, coefficient) in coefficients.enumerated() {
            sum += coefficient / (shifted + Double(index) + 1)
        }
        let t = shifted + Double(coefficients.count) - 0.5
        return 0.5 * log(2 * Double.pi) + (shifted + 0.5) * log(t) - t + log(sum)
    }

    private struct GLMFit {
        let beta: Double
        let tStatistic: Double
        let pValue: Double
        let degreesOfFreedom: Int
        let arOrder: Int
        let sampleCount: Int
        let taskVariance: Double
        let robustScale: Double
        let psi: [Double]
        let taskBreadRow: [Double]
        let whitenedRegressors: [[Double]]
    }

    private enum AnalysisError: LocalizedError {
        case invalidTask(String)
        case invalidRecording(String)
        case singularDesign(String)

        var errorDescription: String? {
            switch self {
            case .invalidTask(let message), .invalidRecording(let message), .singularDesign(let message):
                message
            }
        }
    }
}

struct TaskGLMSummaryView: View {
    let analysis: TaskGLMAnalysis?
    let errorMessage: String?
    let device: CaptureDevice?
    let isDeviceFree: Bool

    private var fnirsEstimates: [TaskGLMEstimate] {
        analysis?.estimates.filter { $0.modality == .fnirs } ?? []
    }

    private var eegEstimates: [TaskGLMEstimate] {
        analysis?.estimates.filter { $0.modality == .eeg } ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Task activation analysis")
                .font(.headline)

            if isDeviceFree {
                Text("No physiological signal was recorded, so a task GLM could not be fitted.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if let errorMessage {
                Label("Task GLM analysis was unavailable: \(errorMessage)", systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(AppPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let analysis {
                if !fnirsEstimates.isEmpty {
                    if let jointEstimates = analysis.fnirsJointEstimates, !jointEstimates.isEmpty {
                        TaskGLMActivationMapView(
                            title: "fNIRS · joint HbO₂ / HbR activation",
                            estimates: [],
                            fnirsJointEstimates: jointEstimates
                        )
                        TaskGLMJointEstimateTable(estimates: jointEstimates)
                    } else {
                        Text("The paired HbO₂/HbR covariance needed for a joint fNIRS statistic is unavailable for this saved analysis.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if !eegEstimates.isEmpty {
                    TaskGLMActivationMapView(title: "EEG · alpha / beta", estimates: eegEstimates)
                    TaskGLMEstimateTable(estimates: eegEstimates)
                }
                Text("\(analysis.method). \(analysis.basisFunction). fNIRS T² combines paired HbO₂/HbR task coefficients and their robust covariance; its p-value uses the asymptotic chi-square distribution (2 df). EEG p-values use two-sided t-tests.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(analysis.warnings, id: \.self) { warning in
                    Label(warning, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(AppPalette.warning)
                }
                Text("Exploratory signal analysis only; not a clinical interpretation.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if device != nil {
                ProgressView("Running offline task GLM…")
                    .tint(AppPalette.cyan)
            } else {
                Text("No recording device was selected for this task.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))
    }
}

private struct TaskGLMActivationMapView: View {
    let title: String
    let estimates: [TaskGLMEstimate]
    var fnirsJointEstimates: [TaskGLMJointEstimate] = []

    var body: some View {
        VStack(spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
            GeometryReader { geometry in
                ZStack {
                    Image("BrainUnderLay")
                        .resizable()
                        .scaledToFit()
                    ForEach(estimates) { estimate in
                        let point = markerPoint(for: estimate)
                        Circle()
                            .fill(
                                RadialGradient(
                                    colors: [markerColor(for: estimate).opacity(markerOpacity(for: estimate)), .clear],
                                    center: .center,
                                    startRadius: 1,
                                    endRadius: 25
                                )
                            )
                            .overlay {
                                Circle()
                                    .stroke(markerColor(for: estimate).opacity(0.95), lineWidth: 2)
                                    .padding(8)
                            }
                            .frame(width: 50, height: 50)
                            .position(
                                x: geometry.size.width * point.x,
                                y: geometry.size.height * point.y
                            )
                            .accessibilityLabel(
                                "\(estimate.channel) \(estimate.measure), t \(String(format: "%.2f", estimate.tStatistic))"
                            )
                    }
                    ForEach(fnirsJointEstimates) { estimate in
                        let point = CGPoint(x: estimate.region == "left" ? 0.32 : 0.68, y: 0.50)
                        Circle()
                            .fill(
                                RadialGradient(
                                    colors: [.orange.opacity(jointOpacity(for: estimate)), .clear],
                                    center: .center,
                                    startRadius: 1,
                                    endRadius: 32
                                )
                            )
                            .overlay {
                                Circle()
                                    .stroke(.orange.opacity(0.95), lineWidth: 3)
                                    .padding(9)
                            }
                            .frame(width: 64, height: 64)
                            .position(
                                x: geometry.size.width * point.x,
                                y: geometry.size.height * point.y
                            )
                            .accessibilityLabel(
                                "\(estimate.region.capitalized) fNIRS joint T squared \(String(format: "%.2f", estimate.tSquared))"
                            )
                    }
                }
            }
            .aspectRatio(1.25, contentMode: .fit)
            .frame(maxHeight: 250)
            HStack(spacing: 12) {
                if !fnirsJointEstimates.isEmpty {
                    Label("Joint HbO₂/HbR T²", systemImage: "circle.fill").foregroundStyle(.orange)
                    Text("Marker opacity reflects T²")
                        .foregroundStyle(.secondary)
                } else {
                    Label("Positive β", systemImage: "circle.fill").foregroundStyle(.red)
                    Label("Negative β", systemImage: "circle.fill").foregroundStyle(.blue)
                    Text("Opacity reflects |t|")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption2)
        }
    }

    private func markerPoint(for estimate: TaskGLMEstimate) -> CGPoint {
        if estimate.modality == .fnirs {
            let x = estimate.region == "left" ? 0.32 : 0.68
            let y = estimate.measure == "HbO2" ? 0.44 : 0.56
            return CGPoint(x: x, y: y)
        }
        let center: CGPoint
        switch estimate.channel {
        case "AF7": center = CGPoint(x: 0.35, y: 0.30)
        case "AF8": center = CGPoint(x: 0.65, y: 0.30)
        case "TP9": center = CGPoint(x: 0.35, y: 0.68)
        case "TP10": center = CGPoint(x: 0.65, y: 0.68)
        default: center = CGPoint(x: 0.5, y: 0.22)
        }
        let bandOffset = estimate.measure == "Alpha" ? -0.025 : 0.025
        return CGPoint(x: center.x + bandOffset, y: center.y)
    }

    private func markerColor(for estimate: TaskGLMEstimate) -> Color {
        estimate.beta >= 0 ? .red : .blue
    }

    private func markerOpacity(for estimate: TaskGLMEstimate) -> Double {
        min(0.9, max(0.18, abs(estimate.tStatistic) / 5))
    }

    private func jointOpacity(for estimate: TaskGLMJointEstimate) -> Double {
        min(0.9, max(0.2, estimate.tSquared / 10))
    }
}

private struct TaskGLMJointEstimateTable: View {
    let estimates: [TaskGLMJointEstimate]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Hemisphere")
                Spacer()
                Text("T²")
                    .frame(width: 72, alignment: .trailing)
                Text("p")
                    .frame(width: 58, alignment: .trailing)
            }
            .font(.caption2.weight(.bold))
            .foregroundStyle(.secondary)
            .padding(.vertical, 7)
            ForEach(estimates) { estimate in
                HStack {
                    Text(estimate.region.capitalized)
                    Spacer()
                    Text(String(format: "%.2f", estimate.tSquared))
                        .frame(width: 72, alignment: .trailing)
                    Text(estimate.pValue < 0.001 ? "<.001" : String(format: "%.3f", estimate.pValue))
                        .frame(width: 58, alignment: .trailing)
                }
                .font(.caption.monospacedDigit())
                .padding(.vertical, 6)
                Divider().overlay(AppPalette.background)
            }
        }
        .padding(.horizontal, 8)
        .background(AppPalette.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityLabel("Joint fNIRS task activation T squared by hemisphere")
    }
}

private struct TaskGLMEstimateTable: View {
    let estimates: [TaskGLMEstimate]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Channel")
                Spacer()
                Text("Signal")
                    .frame(width: 68, alignment: .trailing)
                Text("β")
                    .frame(width: 62, alignment: .trailing)
                Text("t")
                    .frame(width: 74, alignment: .trailing)
                Text("p")
                    .frame(width: 58, alignment: .trailing)
            }
            .font(.caption2.weight(.bold))
            .foregroundStyle(.secondary)
            .padding(.vertical, 7)
            ForEach(estimates) { estimate in
                HStack {
                    Text(estimate.channel)
                        .lineLimit(1)
                    Spacer(minLength: 3)
                    Text(estimate.measure)
                        .frame(width: 68, alignment: .trailing)
                    Text(String(format: "%.3g", estimate.beta))
                        .frame(width: 62, alignment: .trailing)
                    Text(String(format: "%.2f (%d)", estimate.tStatistic, estimate.degreesOfFreedom))
                        .frame(width: 74, alignment: .trailing)
                    Text(estimate.pValue < 0.001 ? "<.001" : String(format: "%.3f", estimate.pValue))
                        .frame(width: 58, alignment: .trailing)
                }
                .font(.caption.monospacedDigit())
                .padding(.vertical, 6)
                Divider().overlay(AppPalette.background)
            }
        }
        .padding(.horizontal, 8)
        .background(AppPalette.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
    }
}

private extension Collection where Element == Double {
    func partitioningIndex(where predicate: (Element) -> Bool) -> Index {
        var lower = startIndex
        var upper = endIndex
        while lower < upper {
            let middle = index(lower, offsetBy: distance(from: lower, to: upper) / 2)
            if predicate(self[middle]) {
                upper = middle
            } else {
                lower = index(after: middle)
            }
        }
        return lower
    }
}
