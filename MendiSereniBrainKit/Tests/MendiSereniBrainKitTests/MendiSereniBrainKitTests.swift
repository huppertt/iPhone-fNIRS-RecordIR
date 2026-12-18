import XCTest
@testable import MendiSereniBrainKit

final class MendiSereniBrainKitTests: XCTestCase {
    func testEEGQualityEstimatorRejectsFlatline() throws {
        let report = try XCTUnwrap(EEGQualityEstimator.evaluate(samples: Array(repeating: 0, count: 1_000)))
        XCTAssertFalse(report.allGood)
        XCTAssertEqual(report.channel?.level, .poor)
    }

    func testEEGQualityEstimatorAcceptsUsableAmplitude() throws {
        let samples = (0..<1_000).map { index in
            100 * sin(2 * Double.pi * Double(index) / 100)
        }
        let report = try XCTUnwrap(EEGQualityEstimator.evaluate(samples: samples))
        XCTAssertTrue(report.allGood)
    }

    func testEEGQualityEstimatorAllowsFairAmplitudeBelowPoorThreshold() throws {
        let samples = (0..<1_000).map { index in
            3_000 * sqrt(2) * sin(2 * Double.pi * 10 * Double(index) / 250)
        }

        let report = try XCTUnwrap(EEGQualityEstimator.evaluate(samples: samples))

        XCTAssertEqual(report.channel?.stdRawUnits ?? 0, 3_000, accuracy: 30)
        XCTAssertEqual(report.channel?.level, .good)
        XCTAssertTrue(report.allGood)
    }

    func testEEGQualityEstimatorKeepsThresholdBoundaryAtFairLevel() throws {
        let samples = (0..<1_000).map { index in
            3_500 * sqrt(2) * sin(2 * Double.pi * 10 * Double(index) / 250)
        }

        let report = try XCTUnwrap(EEGQualityEstimator.evaluate(samples: samples))

        XCTAssertEqual(report.channel?.stdRawUnits ?? 0, 3_500, accuracy: 30)
        XCTAssertEqual(report.channel?.level, .good)
    }

    func testEEGQualityEstimatorMarksAmplitudeAbovePoorThresholdAsPoor() throws {
        let samples = (0..<1_000).map { index in
            3_600 * sqrt(2) * sin(2 * Double.pi * 10 * Double(index) / 250)
        }

        let report = try XCTUnwrap(EEGQualityEstimator.evaluate(samples: samples))

        XCTAssertEqual(report.channel?.stdRawUnits ?? 0, 3_600, accuracy: 30)
        XCTAssertEqual(report.channel?.level, .poor)
        XCTAssertFalse(report.allGood)
    }

    func testEEGQualityEstimatorUsesRelaxedLimitsOnlyWithValidFNIRS() throws {
        let samples = (0..<2_500).map { index in
            8_000 * sin(2 * Double.pi * 10 * Double(index) / 250)
        }

        let eegOnly = try XCTUnwrap(EEGQualityEstimator.evaluate(samples: samples))
        let withFNIRS = try XCTUnwrap(EEGQualityEstimator.evaluate(samples: samples, hasValidFNIRS: true))

        XCTAssertFalse(eegOnly.allGood)
        XCTAssertTrue(withFNIRS.allGood)
        XCTAssertEqual(eegOnly.poorThresholdRawUnits, 3_500)
        XCTAssertEqual(withFNIRS.poorThresholdRawUnits, EEGQualityEstimator.fnirsBackedPoorThresholdRawUnits)
    }

    func testEEGQualityEstimatorAllowsLargerResidualAmplitudeWithValidFNIRS() throws {
        let samples = (0..<2_500).map { index in
            50_000 * sin(2 * Double.pi * 10 * Double(index) / 250)
        }

        let strict = try XCTUnwrap(EEGQualityEstimator.evaluate(samples: samples))
        let fnirsBacked = try XCTUnwrap(
            EEGQualityEstimator.evaluate(samples: samples, hasValidFNIRS: true)
        )

        XCTAssertFalse(strict.allGood)
        XCTAssertTrue(fnirsBacked.allGood)
    }

    func testSereniBrainFilterRemovesSlowDriftAndIsolatedOutlier() {
        let sampleRate = 250.12
        let samples = (0..<5_000).map { index -> Double in
            let time = Double(index) / sampleRate
            let eeg = 1_000 * sin(2 * .pi * 10 * time)
            let drift = 100_000 * sin(2 * .pi * 0.1 * time)
            return eeg + drift + (index == 2_500 ? 1_000_000 : 0)
        }

        let filtered = EEGSignalFilter.process(samples, sampleRateHz: sampleRate)
        let start = 1_000
        let steadyState = Array(filtered[start..<(filtered.count - start)])
        let standardDeviation = sqrt(
            steadyState.reduce(0) { $0 + $1 * $1 } / Double(steadyState.count)
        )

        XCTAssertEqual(filtered.count, samples.count)
        XCTAssertLessThan(standardDeviation, 1_000)
        XCTAssertLessThan(abs(filtered[2_500]), 1_000)
    }

    func testSereniBrainFilterPreservesAlphaAndBetaFrequencyComponents() {
        let sampleRate = 250.12
        let samples = (0..<5_000).map { index -> Double in
            let time = Double(index) / sampleRate
            return 500 * sin(2 * .pi * 10 * time) + 300 * sin(2 * .pi * 20 * time)
        }
        let filtered = EEGSignalFilter.process(samples, sampleRateHz: sampleRate)
        let interior = Array(filtered[1_000..<(filtered.count - 1_000)])
        let std = sqrt(interior.reduce(0) { $0 + $1 * $1 } / Double(interior.count))

        XCTAssertGreaterThan(std, 300)
        XCTAssertLessThan(std, 600)
    }

    func testEEGFilterAlsoDenoisesMuseScaleSignals() {
        let sampleRate = 256.0
        let samples = (0..<5_120).map { index -> Double in
            let time = Double(index) / sampleRate
            let alpha = 15 * sin(2 * .pi * 10 * time)
            let beta = 8 * sin(2 * .pi * 20 * time)
            let drift = 120 * sin(2 * .pi * 0.1 * time)
            return alpha + beta + drift + (index == 2_560 ? 500 : 0)
        }

        let filtered = EEGSignalFilter.process(
            samples,
            sampleRateHz: sampleRate,
            outlierDeviationFloor: 100
        )
        let interior = Array(filtered[1_024..<(filtered.count - 1_024)])
        let rms = sqrt(interior.reduce(0) { $0 + $1 * $1 } / Double(interior.count))

        XCTAssertLessThan(rms, 20)
        XCTAssertGreaterThan(rms, 8)
        XCTAssertLessThan(abs(filtered[2_560]), 20)
    }

    func testEEGDecoderReadsSignedSamplesAndCounterFromFixedFrame() throws {
        var packet = [UInt8](repeating: 0, count: 92)
        for sample in 0..<10 {
            let offset = 12 + sample * 7
            let signedValue: Int32 = sample == 0 ? -1 : Int32(sample)
            let encoded = UInt32(bitPattern: signedValue) & 0x00FF_FFFF
            packet[offset] = UInt8(encoded & 0xFF)
            packet[offset + 1] = UInt8((encoded >> 8) & 0xFF)
            packet[offset + 2] = UInt8((encoded >> 16) & 0xFF)

            let counter = UInt16(100 + sample)
            packet[offset + 5] = UInt8(counter & 0xFF)
            packet[offset + 6] = UInt8(counter >> 8)
        }

        let decoded = decode_eeg(Data(packet))
        XCTAssertEqual(decoded["eeg"]?.count, 10)
        XCTAssertEqual(decoded["eeg"]?.first, -1)
        XCTAssertEqual(decoded["sampleCounter"], (100..<110).map(Double.init))
        XCTAssertEqual(decoded["acc"]?.count, 6)
    }

    func testEEGDecoderRejectsTruncatedFrame() {
        XCTAssertTrue(decode_eeg(Data(repeating: 0, count: 91)).isEmpty)
    }

    func testEEGSampleCounterTrackerCountsGapsDuplicatesAndWrap() {
        var tracker = EEGSampleCounterTracker()
        tracker.append([65_534, 65_535, 0, 2, 2])

        XCTAssertEqual(tracker.missingSamples, 1)
        XCTAssertEqual(tracker.duplicateSamples, 1)
        XCTAssertEqual(tracker.counterResets, 0)
    }
}
