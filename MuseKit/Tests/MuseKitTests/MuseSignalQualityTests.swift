import XCTest
@testable import MuseKit

final class MuseSignalQualityTests: XCTestCase {

    /// Builds a synthetic cardiac-band signal (a 1.2 Hz sine, roughly a 72bpm heart rate) plus
    /// independent noise for the given number of samples at `fs` Hz.
    private func cardiacSignal(nSamples: Int, fs: Double, phase: Double = 0, noiseAmplitude: Double = 0, seed: UInt64 = 1) -> [Float] {
        var rng = SeededGenerator(seed: seed)
        var samples = [Float](repeating: 0, count: nSamples)
        for i in 0..<nSamples {
            let t = Double(i) / fs
            let cardiac = sin(2 * Double.pi * 1.2 * t + phase)
            let noise = noiseAmplitude * Double.random(in: -1...1, using: &rng)
            samples[i] = Float(100.0 + cardiac + noise)
        }
        return samples
    }

    private func labelFor(channel: MuseFNIRSChannel, nm: Double) -> String {
        "OPTICS_\(channel.rawValue)_\(String(format: "%.0f", nm))"
    }

    func testEvaluateReportsGoodQualityForWellCorrelatedChannels() throws {
        let fs = 64.0
        let nSamples = Int(fs * 20) // 20s check, matches the app's default duration.
        let times = (0..<nSamples).map { Double($0) / fs }

        guard let nmA = MuseOptics16Wavelength.block2Nm, let nmB = MuseOptics16Wavelength.block3Nm else {
            XCTFail("Expected both long-reach wavelength blocks to be assigned real wavelengths.")
            return
        }

        var columns: [String: [Float]] = [:]
        for channel in MuseFNIRSChannel.allCases {
            // Same cardiac phase, tiny independent noise -> both wavelengths should correlate
            // strongly, i.e. good scalp coupling.
            columns[labelFor(channel: channel, nm: nmA)] = cardiacSignal(nSamples: nSamples, fs: fs, noiseAmplitude: 0.02, seed: 1)
            columns[labelFor(channel: channel, nm: nmB)] = cardiacSignal(nSamples: nSamples, fs: fs, noiseAmplitude: 0.02, seed: 2)
        }

        let report = try XCTUnwrap(MuseFNIRSQualityEstimator.evaluate(times: times, columns: columns))
        XCTAssertEqual(report.channels.count, MuseFNIRSChannel.allCases.count)
        XCTAssertTrue(report.allGood, "Expected all channels to pass with correlated cardiac signals: \(report.channels)")
        for quality in report.channels {
            XCTAssertGreaterThanOrEqual(quality.sci, MuseFNIRSQualityEstimator.sciPoorThreshold)
        }
    }

    func testEvaluateFlagsPoorlyCorrelatedChannelBelowThreshold() throws {
        let fs = 64.0
        let nSamples = Int(fs * 20)
        let times = (0..<nSamples).map { Double($0) / fs }

        guard let nmA = MuseOptics16Wavelength.block2Nm, let nmB = MuseOptics16Wavelength.block3Nm else {
            XCTFail("Expected both long-reach wavelength blocks to be assigned real wavelengths.")
            return
        }

        var columns: [String: [Float]] = [:]
        for channel in MuseFNIRSChannel.allCases {
            if channel == .leftLong {
                // Independent random noise on each wavelength for this one channel -> should
                // score poorly and fail the threshold, simulating bad scalp contact.
                columns[labelFor(channel: channel, nm: nmA)] = cardiacSignal(nSamples: nSamples, fs: fs, noiseAmplitude: 5.0, seed: 10)
                columns[labelFor(channel: channel, nm: nmB)] = cardiacSignal(nSamples: nSamples, fs: fs, phase: .pi, noiseAmplitude: 5.0, seed: 20)
            } else {
                columns[labelFor(channel: channel, nm: nmA)] = cardiacSignal(nSamples: nSamples, fs: fs, noiseAmplitude: 0.02, seed: 1)
                columns[labelFor(channel: channel, nm: nmB)] = cardiacSignal(nSamples: nSamples, fs: fs, noiseAmplitude: 0.02, seed: 2)
            }
        }

        let report = try XCTUnwrap(MuseFNIRSQualityEstimator.evaluate(times: times, columns: columns))
        XCTAssertFalse(report.allGood)
        let failing = try XCTUnwrap(report.quality(for: .leftLong))
        XCTAssertFalse(failing.isGood)
        XCTAssertEqual(report.failingChannels.map(\.channel), [.leftLong])
    }

    func testEvaluateReturnsNilWhenRequiredColumnsAreMissing() {
        let report = MuseFNIRSQualityEstimator.evaluate(times: [0, 1, 2], columns: [:])
        XCTAssertNil(report)
    }

    private func goodEEGReport() -> MuseEEGQualityReport {
        MuseEEGQualityReport(
            excellentThresholdMicrovolts: MuseEEGQualityEstimator.excellentThresholdMicrovolts,
            poorThresholdMicrovolts: MuseEEGQualityEstimator.poorThresholdMicrovolts,
            electrodes: MuseEEGElectrode.allCases.filter { !$0.isReference }.map {
                MuseEEGElectrodeQuality(electrode: $0, stdMicrovolts: 20, level: .excellent)
            },
            isLikelyUpsideDown: false,
            isPlaceholder: false
        )
    }

    func testSignalQualityReportPassedRequiresAllFNIRSChannelsGood() {
        let goodChannel = MuseFNIRSChannelQuality(channel: .leftLong, sci: 0.95, level: .excellent)
        let badChannel = MuseFNIRSChannelQuality(channel: .rightLong, sci: 0.2, level: .poor)

        let allGoodReport = MuseSignalQualityReport(
            fnirs: MuseFNIRSQualityReport(poorThreshold: 0.75, excellentThreshold: 0.9, channels: [goodChannel]),
            eeg: goodEEGReport()
        )
        XCTAssertTrue(allGoodReport.passed)

        let mixedReport = MuseSignalQualityReport(
            fnirs: MuseFNIRSQualityReport(poorThreshold: 0.75, excellentThreshold: 0.9, channels: [goodChannel, badChannel]),
            eeg: goodEEGReport()
        )
        XCTAssertFalse(mixedReport.passed)

        let noFNIRSReport = MuseSignalQualityReport(fnirs: nil, eeg: goodEEGReport())
        XCTAssertFalse(noFNIRSReport.passed)
    }

    func testEEGQualityEstimatorFlagsHighAmplitudeChannelsAsBad() throws {
        let fs = 256.0
        let nSamples = Int(fs * 20)
        var columns: [String: [Float]] = [:]
        // AF7/AF8/TP10 clean, low-amplitude (good contact); TP9 noisy/high-amplitude (bad contact).
        columns["EEG_AF7"] = cardiacSignal(nSamples: nSamples, fs: fs, noiseAmplitude: 10, seed: 1)
        columns["EEG_AF8"] = cardiacSignal(nSamples: nSamples, fs: fs, noiseAmplitude: 10, seed: 2)
        columns["EEG_TP10"] = cardiacSignal(nSamples: nSamples, fs: fs, noiseAmplitude: 10, seed: 3)
        columns["EEG_TP9"] = cardiacSignal(nSamples: nSamples, fs: fs, noiseAmplitude: 200, seed: 4)

        let report = try XCTUnwrap(MuseEEGQualityEstimator.evaluate(columns: columns, isLikelyUpsideDown: false))
        XCTAssertEqual(report.electrodes.count, 4)
        XCTAssertFalse(report.isPlaceholder)
        XCTAssertFalse(report.passed)
        let tp9 = try XCTUnwrap(report.quality(for: .tp9))
        XCTAssertFalse(tp9.isGood)
        XCTAssertEqual(tp9.level, .poor)
        for electrode in [MuseEEGElectrode.af7, .af8, .tp10] {
            let quality = try XCTUnwrap(report.quality(for: electrode))
            XCTAssertTrue(quality.isGood)
        }
    }

    func testEEGQualityLevelsClassifyExcellentGoodAndPoor() {
        XCTAssertEqual(MuseEEGQualityEstimator.evaluate(
            columns: ["EEG_AF7": [Float](repeating: 40, count: 10)],
            isLikelyUpsideDown: false
        )?.quality(for: .af7)?.level, .excellent)

        // Values below use a std computed from an alternating +/-x sequence: std == x.
        let goodSamples: [Float] = (0..<200).map { $0 % 2 == 0 ? 70 : -70 }
        XCTAssertEqual(MuseEEGQualityEstimator.evaluate(
            columns: ["EEG_AF7": goodSamples],
            isLikelyUpsideDown: false
        )?.quality(for: .af7)?.level, .good)

        let poorSamples: [Float] = (0..<200).map { $0 % 2 == 0 ? 100 : -100 }
        XCTAssertEqual(MuseEEGQualityEstimator.evaluate(
            columns: ["EEG_AF7": poorSamples],
            isLikelyUpsideDown: false
        )?.quality(for: .af7)?.level, .poor)
    }

    func testFNIRSQualityLevelsClassifyExcellentGoodAndPoor() {
        XCTAssertEqual(MuseFNIRSQualityEstimator.level(forSCI: 0.95), .excellent)
        XCTAssertEqual(MuseFNIRSQualityEstimator.level(forSCI: 0.8), .good)
        XCTAssertEqual(MuseFNIRSQualityEstimator.level(forSCI: 0.5), .poor)
    }

    func testEEGQualityEstimatorReturnsNilWithNoData() {
        XCTAssertNil(MuseEEGQualityEstimator.evaluate(columns: [:], isLikelyUpsideDown: false))
    }

    func testOrientationEstimatorDetectsUpsideDownFromAccZSign() {
        XCTAssertEqual(MuseOrientationEstimator.evaluate(accZ: [0.9, 0.95, 0.92]), false)
        XCTAssertEqual(MuseOrientationEstimator.evaluate(accZ: [-0.9, -0.95, -0.92]), true)
        XCTAssertNil(MuseOrientationEstimator.evaluate(accZ: []))
    }

    func testEEGQualityReportFailsWhenLikelyUpsideDownEvenWithGoodElectrodes() {
        var report = goodEEGReport()
        XCTAssertTrue(report.passed)
        report = MuseEEGQualityReport(
            excellentThresholdMicrovolts: report.excellentThresholdMicrovolts,
            poorThresholdMicrovolts: report.poorThresholdMicrovolts,
            electrodes: report.electrodes,
            isLikelyUpsideDown: true,
            isPlaceholder: false
        )
        XCTAssertFalse(report.passed)
    }
}

/// Small deterministic PRNG so noise in these tests is reproducible across runs/platforms.
private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E3779B97F4A7C15 }
    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}
