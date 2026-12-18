import XCTest
@testable import MuseKit

final class MuseKalmanGLMTests: XCTestCase {
    // MARK: Canonical HRF

    func testHRFKernelSumsToOne() {
        let kernel = MuseCanonicalHRF.kernel(fs: 4.0)
        XCTAssertEqual(kernel.reduce(0, +), 1.0, accuracy: 1e-9)
    }

    func testHRFKernelHasExpectedLength() {
        // duration=32s at fs=4Hz -> 32*4 + 1 samples.
        let kernel = MuseCanonicalHRF.kernel(fs: 4.0)
        XCTAssertEqual(kernel.count, 129)
    }

    func testHRFKernelPeaksBeforeUndershoot() {
        let kernel = MuseCanonicalHRF.kernel(fs: 4.0)
        let peakIndex = kernel.indices.max { kernel[$0] < kernel[$1] }!
        // Peak should be positive and occur near ~4s (index ~16 at 4Hz).
        XCTAssertGreaterThan(kernel[peakIndex], 0)
        XCTAssertLessThan(peakIndex, 40)
        // The tail (post-undershoot-time region) should go negative (undershoot).
        let tailMin = kernel.suffix(30).min()!
        XCTAssertLessThan(tailMin, 0)
    }

    // MARK: HRF convolver

    func testHRFConvolverIsCausal() {
        let kernel: [Double] = [1, 0.5, 0.25]
        let convolver = MuseHRFConvolver(kernel: kernel)
        // Before any nonzero input, output must be 0.
        XCTAssertEqual(convolver.step(0), 0)
        // A single impulse of 1 should produce exactly the (reversed-time) kernel values over
        // the next `kernel.count` steps: output_t = sum_k kernel[k] * history[k], where
        // history[0] is the newest input.
        XCTAssertEqual(convolver.step(1), 1 * 1.0) // history = [1, 0, 0]
        XCTAssertEqual(convolver.step(0), 1 * 0.5) // history = [0, 1, 0]
        XCTAssertEqual(convolver.step(0), 1 * 0.25) // history = [0, 0, 1]
        XCTAssertEqual(convolver.step(0), 0) // history = [0, 0, 0]
    }

    // MARK: MuseKalmanRLS

    func testKalmanRLSConvergesOnNoiseFreeLinearModel() {
        // y = 2*x0 + 3*x1 + 1 exactly, no noise -- both robust and non-robust filters should
        // converge close to the true coefficients given enough samples.
        for robust in [false, true] {
            let model = MuseKalmanRLS(np: 3, Q: 0, robust: robust)
            var rng = SystemRandomNumberGenerator()
            for _ in 0..<500 {
                let x0 = Double.random(in: -1...1, using: &rng)
                let x1 = Double.random(in: -1...1, using: &rng)
                let y = 2 * x0 + 3 * x1 + 1
                model.update(y: y, x: [x0, x1, 1])
            }
            XCTAssertEqual(model.B[0], 2, accuracy: 0.05, "robust=\(robust)")
            XCTAssertEqual(model.B[1], 3, accuracy: 0.05, "robust=\(robust)")
            XCTAssertEqual(model.B[2], 1, accuracy: 0.05, "robust=\(robust)")
        }
    }

    func testKalmanRLSTstatIsFiniteAndGrowsWithMoreData() {
        let model = MuseKalmanRLS(np: 2, Q: 0, robust: true)
        for _ in 0..<10 {
            model.update(y: 5, x: [1, 1])
        }
        let earlyTstat = abs(model.tstat[0])
        for _ in 0..<200 {
            model.update(y: 5, x: [1, 1])
        }
        let laterTstat = abs(model.tstat[0])
        XCTAssertTrue(earlyTstat.isFinite)
        XCTAssertTrue(laterTstat.isFinite)
        XCTAssertGreaterThan(laterTstat, earlyTstat)
    }

    func testKalmanRLSRobustDownweightsOutliers() {
        // Fit y = x with mostly-consistent data, but include a handful of huge outliers after
        // burn-in; the robust filter's coefficient should stay much closer to 1 than a
        // non-robust filter exposed to the same data.
        let robustModel = MuseKalmanRLS(np: 1, Q: 0, robust: true)
        let plainModel = MuseKalmanRLS(np: 1, Q: 0, robust: false)
        for i in 0..<200 {
            let x = 1.0
            let y = (i % 20 == 0 && i > 40) ? 500.0 : 1.0 // occasional huge outlier.
            robustModel.update(y: y, x: [x])
            plainModel.update(y: y, x: [x])
        }
        XCTAssertLessThan(abs(robustModel.B[0] - 1), abs(plainModel.B[0] - 1))
    }

    // MARK: MuseKalmanGLMProcessor

    func testGLMProcessorProducesNoSamplesWithoutExpectedEvents() {
        let processor = MuseKalmanGLMProcessor()
        processor.reset(expectedEvents: [], Q: 0)

        var received: [MuseGLMSample] = []
        processor.onSample = { received.append($0) }

        processor.ingestFNIRS(makeFNIRSSample(time: 0))
        processor.ingestEEG(makeEEGSample(time: 0))
        processor.tick(at: 0, eventValues: [:])

        XCTAssertTrue(received.isEmpty)
    }

    func testGLMProcessorProducesNoSamplesWithoutFNIRSData() {
        let processor = MuseKalmanGLMProcessor()
        processor.reset(expectedEvents: ["Congruent"], Q: 0)

        var received: [MuseGLMSample] = []
        processor.onSample = { received.append($0) }

        processor.tick(at: 0, eventValues: ["Congruent": 1])

        XCTAssertTrue(received.isEmpty)
    }

    func testGLMProcessorRecoversStrongerSignalForCorrelatedChannel() {
        let processor = MuseKalmanGLMProcessor()
        processor.reset(expectedEvents: ["Congruent"], Q: 0)

        var samples: [MuseGLMSample] = []
        processor.onSample = { samples.append($0) }

        let fs = MuseRealtimeProcessor.outputRateHz
        var rng = SystemRandomNumberGenerator()
        var t = 0.0
        // Alternate 5s blocks on/off for ~100s to build up a reasonable design, feeding a fixed
        // fNIRS sample (short channels held constant) and checking that the "active" long
        // channel (hboLeft, driven directly by the raw event value plus noise) ends up with a
        // clearly larger-magnitude tstat than a channel fed pure noise (hbrLeft).
        let ticks = Int(100 * fs)
        for i in 0..<ticks {
            let blockOn = (i / Int(5 * fs)) % 2 == 0
            let raw = blockOn ? 1.0 : 0.0
            let noise = Double.random(in: -0.05...0.05, using: &rng)
            let fnirs = MuseFNIRSRealtimeSample(
                time: t,
                hbo2: [.leftLong: raw + noise, .rightLong: noise, .leftShort: 0, .rightShort: 0],
                hbr: [.leftLong: noise, .rightLong: noise, .leftShort: 0, .rightShort: 0]
            )
            processor.ingestFNIRS(fnirs)
            processor.tick(at: t, eventValues: ["Congruent": raw])
            t += 1.0 / fs
        }

        guard let last = samples.last else {
            return XCTFail("expected at least one GLM sample")
        }
        let activeTstat = abs(last.tstat[.hboLeft]?["Congruent"] ?? 0)
        let noiseTstat = abs(last.tstat[.hbrLeft]?["Congruent"] ?? 0)
        XCTAssertTrue(activeTstat.isFinite)
        XCTAssertTrue(noiseTstat.isFinite)
        XCTAssertGreaterThan(activeTstat, noiseTstat)
    }

    func testActivityIsTstatTimesDesignValueAndDecaysWithDesignMatrix() {
        let processor = MuseKalmanGLMProcessor()
        processor.reset(expectedEvents: ["Congruent"], Q: 0)

        var samples: [MuseGLMSample] = []
        processor.onSample = { samples.append($0) }

        // Warm up with the event on for a while (builds a non-trivial, non-zero beta/tstat),
        // then hold it off for long enough that the HRF-convolved design-matrix value fully
        // decays back to (near) zero.
        let fs = MuseRealtimeProcessor.outputRateHz
        var t = 0.0
        for _ in 0..<Int(20 * fs) {
            let fnirs = makeActiveFNIRSSample(time: t, raw: 1.0)
            processor.ingestFNIRS(fnirs)
            processor.tick(at: t, eventValues: ["Congruent": 1.0])
            t += 1.0 / fs
        }
        for _ in 0..<Int(40 * fs) {
            let fnirs = makeActiveFNIRSSample(time: t, raw: 0.0)
            processor.ingestFNIRS(fnirs)
            processor.tick(at: t, eventValues: ["Congruent": 0.0])
            t += 1.0 / fs
        }

        guard let last = samples.last else {
            return XCTFail("expected at least one GLM sample")
        }

        // `activity` must equal `tstat * designValue` exactly for every channel/condition.
        for (channel, conditions) in last.tstat {
            for (name, tstatValue) in conditions {
                let expected = tstatValue * (last.designValues[name] ?? 0)
                XCTAssertEqual(last.activity[channel]?[name] ?? .nan, expected, accuracy: 1e-9)
            }
        }

        // The design matrix's event column should have decayed to ~0 after 40s off, so the
        // "brain activity" trace should be ~0 even though beta/tstat themselves remain non-zero.
        XCTAssertEqual(last.designValues["Congruent"] ?? .nan, 0, accuracy: 1e-6)
        let finalActivity = abs(last.activity[.hboLeft]?["Congruent"] ?? .nan)
        let finalTstat = abs(last.tstat[.hboLeft]?["Congruent"] ?? 0)
        XCTAssertEqual(finalActivity, 0, accuracy: 1e-6)
        XCTAssertGreaterThan(finalTstat, 0.01, "beta/tstat should remain non-zero even once activity has decayed")
    }

    // MARK: Helpers

    private func makeActiveFNIRSSample(time: Double, raw: Double) -> MuseFNIRSRealtimeSample {
        MuseFNIRSRealtimeSample(
            time: time,
            hbo2: [.leftLong: raw, .rightLong: 0, .leftShort: 0, .rightShort: 0],
            hbr: [.leftLong: 0, .rightLong: 0, .leftShort: 0, .rightShort: 0]
        )
    }

    private func makeFNIRSSample(time: Double) -> MuseFNIRSRealtimeSample {
        MuseFNIRSRealtimeSample(
            time: time,
            hbo2: [.leftLong: 0, .rightLong: 0, .leftShort: 0, .rightShort: 0],
            hbr: [.leftLong: 0, .rightLong: 0, .leftShort: 0, .rightShort: 0]
        )
    }

    private func makeEEGSample(time: Double) -> MuseEEGBandPowerSample {
        let bands: [MuseEEGBand: Double] = Dictionary(uniqueKeysWithValues: MuseEEGBand.allCases.map { ($0, 0) })
        return MuseEEGBandPowerSample(
            time: time,
            power: Dictionary(uniqueKeysWithValues: MuseEEGElectrode.allCases.map { ($0, bands) })
        )
    }
}
