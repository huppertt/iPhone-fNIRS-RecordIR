import Foundation

/// Robust preprocessing for derived EEG analysis. Raw samples remain unchanged in recordings.
public enum EEGSignalFilter {
    public static let defaultSampleRateHz = 250.12

    public static func process(
        _ samples: [Double],
        sampleRateHz: Double = defaultSampleRateHz,
        outlierDeviationFloor: Double = 10_000
    ) -> [Double] {
        guard samples.count >= 8,
              sampleRateHz.isFinite, sampleRateHz > 70,
              outlierDeviationFloor.isFinite, outlierDeviationFloor > 0,
              samples.allSatisfy(\.isFinite)
        else { return samples }

        let despiked = replaceOutliers(
            samples,
            radius: max(1, Int((sampleRateHz * 0.1).rounded())),
            minimumDeviation: outlierDeviationFloor
        )
        let highPassed = zeroPhaseFilter(
            despiked,
            sampleRateHz: sampleRateHz,
            cutoffHz: 1.0,
            kind: .highPass
        )
        return zeroPhaseFilter(
            highPassed,
            sampleRateHz: sampleRateHz,
            cutoffHz: 35.0,
            kind: .lowPass
        )
    }

    private static func replaceOutliers(
        _ samples: [Double],
        radius: Int,
        minimumDeviation: Double
    ) -> [Double] {
        var result = samples
        for index in samples.indices {
            let start = max(samples.startIndex, index - radius)
            let end = min(samples.endIndex, index + radius + 1)
            let neighborhood = Array(samples[start..<end])
            let center = median(neighborhood)
            let deviations = neighborhood.map { abs($0 - center) }
            let robustSigma = median(deviations) * 1.4826
            let limit = max(minimumDeviation, robustSigma * 6)
            if abs(samples[index] - center) > limit {
                result[index] = center
            }
        }
        return result
    }

    private static func zeroPhaseFilter(
        _ samples: [Double],
        sampleRateHz: Double,
        cutoffHz: Double,
        kind: FilterKind
    ) -> [Double] {
        let section = Biquad(sampleRateHz: sampleRateHz, cutoffHz: cutoffHz, kind: kind)
        let paddingCount = min(samples.count - 1, Int((sampleRateHz * 3).rounded()))
        let left = samples[1...paddingCount].reversed()
        let right = samples[(samples.count - paddingCount - 1)..<(samples.count - 1)].reversed()
        let padded = Array(left) + samples + Array(right)
        let forward = section.apply(padded)
        let backward = section.apply(Array(forward.reversed())).reversed()
        return Array(backward.dropFirst(paddingCount).prefix(samples.count))
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let middle = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[middle - 1] + sorted[middle]) / 2
        }
        return sorted[middle]
    }

    private enum FilterKind {
        case highPass
        case lowPass
    }

    private struct Biquad {
        let b0, b1, b2, a1, a2: Double

        init(sampleRateHz: Double, cutoffHz: Double, kind: FilterKind) {
            let omega = 2 * Double.pi * cutoffHz / sampleRateHz
            let cosine = cos(omega)
            let alpha = sin(omega) / sqrt(2)
            let a0 = 1 + alpha
            switch kind {
            case .highPass:
                b0 = (1 + cosine) / (2 * a0)
                b1 = -(1 + cosine) / a0
                b2 = (1 + cosine) / (2 * a0)
            case .lowPass:
                b0 = (1 - cosine) / (2 * a0)
                b1 = (1 - cosine) / a0
                b2 = (1 - cosine) / (2 * a0)
            }
            a1 = -2 * cosine / a0
            a2 = (1 - alpha) / a0
        }

        func apply(_ samples: [Double]) -> [Double] {
            var output = [Double](repeating: 0, count: samples.count)
            var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
            for index in samples.indices {
                let x = samples[index]
                let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
                output[index] = y
                x2 = x1
                x1 = x
                y2 = y1
                y1 = y
            }
            return output
        }
    }
}
