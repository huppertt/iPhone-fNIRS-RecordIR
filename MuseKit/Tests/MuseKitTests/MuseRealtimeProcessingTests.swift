import XCTest
@testable import MuseKit

final class MuseRealtimeProcessingTests: XCTestCase {

    // MARK: - MuseFNIRSCalibrationEstimator

    private func labelFor(channel: MuseFNIRSChannel, nm: Double) -> String {
        "OPTICS_\(channel.rawValue)_\(String(format: "%.0f", nm))"
    }

    /// A synthetic amplitude signal: a baseline intensity plus a small cardiac-band wobble, so
    /// the calibration estimator's noise-variance weighting has something non-zero to compute.
    private func syntheticAmplitude(nSamples: Int, fs: Double, baseline: Double, wobbleHz: Double = 1.2, wobbleAmplitude: Double = 0.5) -> [Float] {
        (0..<nSamples).map { i in
            let t = Double(i) / fs
            return Float(baseline + wobbleAmplitude * sin(2 * Double.pi * wobbleHz * t))
        }
    }

    func testCalibrationEstimatorProducesFiniteCoefficientsForAllChannels() throws {
        let fs = 64.0
        let nSamples = Int(fs * 20)
        let times = (0..<nSamples).map { Double($0) / fs }

        guard let nm660 = MuseOptics16Wavelength.block0Nm,
              let nmA = MuseOptics16Wavelength.block2Nm,
              let nmB = MuseOptics16Wavelength.block3Nm
        else {
            XCTFail("Expected all three wavelength blocks to be assigned.")
            return
        }

        var columns: [String: [Float]] = [:]
        for channel in MuseFNIRSChannel.allCases {
            let wavelengths = channel.isShort ? [nm660, nmA, nmB] : [nmA, nmB]
            for (index, nm) in wavelengths.enumerated() {
                // Distinct baselines per wavelength/channel, loosely mimicking real attenuation
                // (short channels brighter than long, red dimmer at long separation -- not
                // exercised here since long channels never use 660nm).
                let baseline = channel.isShort ? 20000.0 - Double(index) * 500 : 4000.0 - Double(index) * 200
                columns[labelFor(channel: channel, nm: nm)] = syntheticAmplitude(nSamples: nSamples, fs: fs, baseline: baseline)
            }
        }

        let calibration = try XCTUnwrap(MuseFNIRSCalibrationEstimator.evaluate(times: times, columns: columns))
        XCTAssertEqual(calibration.channels.count, MuseFNIRSChannel.allCases.count)

        for channel in MuseFNIRSChannel.allCases {
            let channelCalibration = try XCTUnwrap(calibration.channels[channel])
            let expectedWavelengthCount = channel.isShort ? 3 : 2
            XCTAssertEqual(channelCalibration.wavelengthsNm.count, expectedWavelengthCount)
            XCTAssertEqual(channelCalibration.hbo2Coefficients.count, expectedWavelengthCount)
            XCTAssertEqual(channelCalibration.hbrCoefficients.count, expectedWavelengthCount)
            for value in channelCalibration.baselineIntensity + channelCalibration.hbo2Coefficients + channelCalibration.hbrCoefficients {
                XCTAssertTrue(value.isFinite, "Expected finite calibration values for \(channel)")
            }
        }
    }

    // MARK: - MuseFFTBandPowerAnalyzer

    func testFFTBandPowerAnalyzerDetectsDominantFrequencyBand() {
        let fs = 256.0
        let windowSize = 512
        // A pure 10Hz sine sits in the alpha band (8-12Hz); delta (0.1-3Hz) and theta (4-7Hz)
        // should show negligible power by comparison.
        let signal = (0..<windowSize).map { i -> Double in
            sin(2 * Double.pi * 10.0 * Double(i) / fs)
        }

        let analyzer = MuseFFTBandPowerAnalyzer(windowSize: windowSize, fs: fs)
        let bands: [MuseEEGBand] = [.delta, .theta, .alpha, .betaTotal]
        let powers = analyzer.bandPowers(signal: signal, bands: bands.map { $0.range })
        let powerByBand = Dictionary(uniqueKeysWithValues: zip(bands, powers))

        XCTAssertGreaterThan(powerByBand[.alpha]!, powerByBand[.delta]! * 10)
        XCTAssertGreaterThan(powerByBand[.alpha]!, powerByBand[.theta]! * 10)
        XCTAssertGreaterThan(powerByBand[.alpha]!, powerByBand[.betaTotal]! * 10)
    }

    // MARK: - MuseRealtimeProcessor

    private func eegBatch(samplesCount: Int, startTime: Double, fs: Double, frequencyHz: Double) -> MuseDecodedBatch {
        let labels = MuseChannelLabels.eeg
        var samples: [MuseTimestampedSample] = []
        samples.reserveCapacity(samplesCount)
        for i in 0..<samplesCount {
            let t = startTime + Double(i) / fs
            let value = Float(50.0 * sin(2 * Double.pi * frequencyHz * t))
            // 4 EEG electrodes + 4 AUX channels, matching MuseChannelLabels.eeg's layout.
            samples.append(MuseTimestampedSample(time: t, values: [Float](repeating: value, count: labels.count)))
        }
        return MuseDecodedBatch(sensorType: .eeg, channelLabels: labels, samples: samples)
    }

    func testRealtimeProcessorProducesEEGBandPowerSamplesDominatedByInputFrequency() {
        let processor = MuseRealtimeProcessor()
        processor.reset(calibration: nil)

        var received: [MuseEEGBandPowerSample] = []
        processor.onEEGBandPowerSample = { received.append($0) }

        // Feed several seconds of a 10Hz (alpha-band) synthetic EEG signal, one sample at a time
        // (matching how single-sample batches arrive from `MuseStreamDecoder` in practice).
        let fs = 256.0
        let totalSamples = Int(fs * 5)
        for i in 0..<totalSamples {
            let batch = eegBatch(samplesCount: 1, startTime: Double(i) / fs, fs: fs, frequencyHz: 10.0)
            processor.ingest([batch])
        }

        XCTAssertFalse(received.isEmpty, "Expected at least one EEG band-power sample after 5s of input.")
        guard let last = received.last else { return }
        for electrode in [MuseEEGElectrode.af7, .af8, .tp9, .tp10] {
            let power = try? XCTUnwrap(last.power[electrode])
            guard let power else { continue }
            XCTAssertGreaterThan(power[.alpha] ?? 0, power[.delta] ?? .infinity)
            XCTAssertGreaterThan(power[.alpha] ?? 0, power[.theta] ?? .infinity)
        }
    }

    private func opticsBatch(times: [Double], columns: [String: [Float]], labelOrder: [String]) -> MuseDecodedBatch {
        let samples = times.indices.map { i in
            MuseTimestampedSample(time: times[i], values: labelOrder.map { columns[$0]?[i] ?? 0 })
        }
        return MuseDecodedBatch(sensorType: .optics, channelLabels: labelOrder, samples: samples)
    }

    func testRealtimeProcessorProducesFiniteFNIRSSamplesGivenCalibration() throws {
        let fs = 64.0
        let calibrationSamples = Int(fs * 20)
        let calibrationTimes = (0..<calibrationSamples).map { Double($0) / fs }

        guard let nm660 = MuseOptics16Wavelength.block0Nm,
              let nmA = MuseOptics16Wavelength.block2Nm,
              let nmB = MuseOptics16Wavelength.block3Nm
        else {
            XCTFail("Expected all three wavelength blocks to be assigned.")
            return
        }

        var calibrationColumns: [String: [Float]] = [:]
        var labelOrder: [String] = []
        for channel in MuseFNIRSChannel.allCases {
            let wavelengths = channel.isShort ? [nm660, nmA, nmB] : [nmA, nmB]
            for (index, nm) in wavelengths.enumerated() {
                let baseline = channel.isShort ? 20000.0 - Double(index) * 500 : 4000.0 - Double(index) * 200
                let label = labelFor(channel: channel, nm: nm)
                calibrationColumns[label] = syntheticAmplitude(nSamples: calibrationSamples, fs: fs, baseline: baseline)
                labelOrder.append(label)
            }
        }

        let calibration = try XCTUnwrap(MuseFNIRSCalibrationEstimator.evaluate(times: calibrationTimes, columns: calibrationColumns))

        let processor = MuseRealtimeProcessor()
        processor.reset(calibration: calibration)

        var received: [MuseFNIRSRealtimeSample] = []
        processor.onFNIRSSample = { received.append($0) }

        // Feed a few seconds of matching synthetic optics data, one native-rate sample at a time.
        let streamSamples = Int(fs * 8)
        for i in 0..<streamSamples {
            let t = Double(i) / fs
            var row: [String: Float] = [:]
            for label in labelOrder {
                row[label] = calibrationColumns[label]?[i % calibrationSamples]
            }
            let batch = opticsBatch(times: [t], columns: row.mapValues { [$0] }, labelOrder: labelOrder)
            processor.ingest([batch])
        }

        XCTAssertFalse(received.isEmpty, "Expected at least one fNIRS sample after 8s of matching optics input.")
        guard let last = received.last else { return }
        for channel in MuseFNIRSChannel.allCases {
            if let hbo2 = last.hbo2[channel] {
                XCTAssertTrue(hbo2.isFinite)
            }
            if let hbr = last.hbr[channel] {
                XCTAssertTrue(hbr.isFinite)
            }
        }
    }

    func testRealtimeProcessorProducesAccelSamplesAtExpectedRate() {
        let processor = MuseRealtimeProcessor()
        processor.reset(calibration: nil)

        var received: [MuseAccelRealtimeSample] = []
        processor.onAccelSample = { received.append($0) }

        let fs = 52.0
        let labels = MuseChannelLabels.accGyro
        let totalSamples = Int(fs * 10) // 10s
        for i in 0..<totalSamples {
            let t = Double(i) / fs
            let sample = MuseTimestampedSample(time: t, values: [0.5, 0.1, 0.9, 0, 0, 0])
            let batch = MuseDecodedBatch(sensorType: .accGyro, channelLabels: labels, samples: [sample])
            processor.ingest([batch])
        }

        // ~4Hz output over 10s -> roughly 40 samples (allow generous tolerance for rounding).
        XCTAssertEqual(received.count, 40, accuracy: 2)
        for sample in received {
            XCTAssertTrue(sample.x.isFinite && sample.y.isFinite && sample.z.isFinite)
        }
    }

    // MARK: - Event design matrix

    func testTickEventRegressorEmitsNothingWithNoExpectedEvents() {
        let processor = MuseRealtimeProcessor()
        processor.reset(calibration: nil, expectedEvents: [])

        var received: [MuseEventRegressorSample] = []
        processor.onEventRegressorSample = { received.append($0) }

        processor.tickEventRegressor(at: 1.0)
        XCTAssertTrue(received.isEmpty)
    }

    func testMarkEventStartAndEndBracketAnIndefiniteSegment() {
        let processor = MuseRealtimeProcessor()
        processor.reset(calibration: nil, expectedEvents: ["Congruent", "Incongruent"])

        var received: [MuseEventRegressorSample] = []
        processor.onEventRegressorSample = { received.append($0) }

        processor.tickEventRegressor(at: 0.0)
        XCTAssertEqual(received.last?.values["Congruent"], 0)
        XCTAssertEqual(received.last?.values["Incongruent"], 0)

        processor.markEventStart("Congruent")
        processor.tickEventRegressor(at: 0.25)
        XCTAssertEqual(received.last?.values["Congruent"], 1)
        XCTAssertEqual(received.last?.values["Incongruent"], 0)

        // Stays "1" across many ticks until a matching end mark arrives.
        processor.tickEventRegressor(at: 5.0)
        XCTAssertEqual(received.last?.values["Congruent"], 1)

        processor.markEventEnd("Congruent")
        processor.tickEventRegressor(at: 5.25)
        XCTAssertEqual(received.last?.values["Congruent"], 0)
    }

    func testMarkEventDurationExpiresAfterGivenSeconds() {
        let processor = MuseRealtimeProcessor()
        processor.reset(calibration: nil, expectedEvents: ["Feedback"])

        var received: [MuseEventRegressorSample] = []
        processor.onEventRegressorSample = { received.append($0) }

        processor.markEventDuration("Feedback", durationSeconds: 2.0, at: 0.0)
        processor.tickEventRegressor(at: 0.5)
        XCTAssertEqual(received.last?.values["Feedback"], 1)

        processor.tickEventRegressor(at: 1.9)
        XCTAssertEqual(received.last?.values["Feedback"], 1)

        processor.tickEventRegressor(at: 2.1)
        XCTAssertEqual(received.last?.values["Feedback"], 0)

        // Stays "0" after expiry.
        processor.tickEventRegressor(at: 3.0)
        XCTAssertEqual(received.last?.values["Feedback"], 0)
    }

    func testUnexpectedEventNamesAreIgnoredByTheDesignMatrix() {
        let processor = MuseRealtimeProcessor()
        processor.reset(calibration: nil, expectedEvents: ["Congruent"])

        var received: [MuseEventRegressorSample] = []
        processor.onEventRegressorSample = { received.append($0) }

        // "SomeOtherName" isn't in expectedEvents, so this should be silently ignored (still
        // logged separately to events.tsv by MuseCentralManager, not exercised in this test).
        processor.markEventStart("SomeOtherName")
        processor.tickEventRegressor(at: 0.25)
        XCTAssertNil(received.last?.values["SomeOtherName"])
        XCTAssertEqual(received.last?.values["Congruent"], 0)
    }

    // MARK: - Per-modality record-flag gating

    func testIngestSkipsDisabledModalities() {
        let processor = MuseRealtimeProcessor()
        processor.reset(calibration: nil, expectedEvents: [], recordFlags: MuseRecordFlags(nirs: true, eeg: false, accel: true))

        var eegReceived = 0
        processor.onEEGBandPowerSample = { _ in eegReceived += 1 }
        var accelReceived = 0
        processor.onAccelSample = { _ in accelReceived += 1 }

        let fs = 256.0
        let totalSamples = Int(fs * 5)
        for i in 0..<totalSamples {
            let batch = eegBatch(samplesCount: 1, startTime: Double(i) / fs, fs: fs, frequencyHz: 10.0)
            processor.ingest([batch])
        }
        XCTAssertEqual(eegReceived, 0, "EEG processing should be skipped when recordFlags.eeg is false.")

        let accelFs = 52.0
        let labels = MuseChannelLabels.accGyro
        for i in 0..<Int(accelFs * 10) {
            let t = Double(i) / accelFs
            let sample = MuseTimestampedSample(time: t, values: [0.5, 0.1, 0.9, 0, 0, 0])
            processor.ingest([MuseDecodedBatch(sensorType: .accGyro, channelLabels: labels, samples: [sample])])
        }
        XCTAssertGreaterThan(accelReceived, 0, "Accelerometer processing should still run when recordFlags.accel is true.")
    }
}
