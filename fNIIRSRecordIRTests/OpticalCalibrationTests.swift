import XCTest
import MuseKit
@testable import fNIIRSRecordIR

@MainActor
final class OpticalCalibrationTests: XCTestCase {
    private func withDefaults(_ body: () throws -> Void) throws {
        let keys = [OpticalCalibrationStore.key(for: .mendiNIRS),
                    OpticalCalibrationStore.key(for: .mendiSereniBrain),
                    OpticalCalibrationStore.key(for: .museFNIRS),
                    "fNIIRSRecordIR.opticalCalibration.mendiNIRS"]
        let original = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer {
            for (key, value) in zip(keys, original) {
                if let value { UserDefaults.standard.set(value, forKey: key) }
                else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        keys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        try body()
    }

    func testDeviceFamiliesUseIndependentWavelengthMatchedDefaults() throws {
        try withDefaults {
            UserDefaults.standard.set(Data("invalid legacy calibration".utf8), forKey: "fNIIRSRecordIR.opticalCalibration.mendiNIRS")
            let mendi = try XCTUnwrap(OpticalCalibrationStore.load(for: .mendiNIRS))
            XCTAssertEqual(mendi.identifier, "paired-rest-20261104-v1-mendi")
            XCTAssertEqual(Set(mendi.scatteringByWavelength.keys), ["660", "805"])
            XCTAssertEqual(try XCTUnwrap(mendi.scattering(for: 660)), 0.02978205112274307, accuracy: 1e-14)

            let brainRecorder = try XCTUnwrap(OpticalCalibrationStore.load(for: .mendiSereniBrain))
            XCTAssertEqual(brainRecorder.identifier, "brain-recorder-rest-20261112-v1")
            XCTAssertEqual(Set(brainRecorder.scatteringByWavelength.keys), ["660", "805"])
            XCTAssertEqual(try XCTUnwrap(brainRecorder.scattering(for: 660)), 0.028784340443536588, accuracy: 1e-14)
            XCTAssertEqual(try XCTUnwrap(brainRecorder.scattering(for: 805)), 0.14227338582376714, accuracy: 1e-14)
            XCTAssertNotEqual(brainRecorder.identifier, mendi.identifier)
            XCTAssertNotEqual(brainRecorder.scatteringByWavelength, mendi.scatteringByWavelength)

            for device in [CaptureDevice.muse, .museFNIRS, .museFNIRSEEG] {
                let calibration = try XCTUnwrap(OpticalCalibrationStore.load(for: device))
                XCTAssertEqual(calibration.identifier, "paired-rest-20261104-v1-muse")
                XCTAssertEqual(Set(calibration.scatteringByWavelength.keys), ["730", "850"])
                XCTAssertEqual(try XCTUnwrap(calibration.scattering(for: 850)), 0.2563792583031544, accuracy: 1e-14)
            }
            for device in [CaptureDevice.cognitiveOnly, .mendiEEG, .museEEG] {
                XCTAssertNil(try OpticalCalibrationStore.load(for: device))
            }
        }
    }

    func testOverridesStayWithinFamilyAndInvalidDataFailsExplicitly() throws {
        try withDefaults {
            let mendi = try XCTUnwrap(OpticalCalibrationStore.load(for: .mendiNIRS))
            var brainRecorder = try XCTUnwrap(OpticalCalibrationStore.load(for: .mendiSereniBrain))
            var muse = try XCTUnwrap(OpticalCalibrationStore.load(for: .museFNIRS))
            muse.identifier = "synthetic-override"
            try OpticalCalibrationStore.save(muse, for: .museFNIRS)
            XCTAssertEqual(try OpticalCalibrationStore.load(for: .museFNIRSEEG)?.identifier, muse.identifier)
            brainRecorder.identifier = "synthetic-brain-recorder-override"
            try OpticalCalibrationStore.save(brainRecorder, for: .mendiSereniBrain)
            XCTAssertEqual(try OpticalCalibrationStore.load(for: .mendiSereniBrain)?.identifier, brainRecorder.identifier)
            XCTAssertEqual(try OpticalCalibrationStore.load(for: .mendiNIRS)?.identifier, mendi.identifier)
            XCTAssertThrowsError(try OpticalCalibrationStore.save(mendi, for: .muse))
            XCTAssertThrowsError(try OpticalCalibrationStore.save(muse, for: .mendiNIRS))
            XCTAssertThrowsError(try OpticalCalibrationStore.save(muse, for: .museEEG))
            let partial = ProvisionalOpticalCalibration(
                scatteringByWavelength: ["730": 0.2], calibratedAt: .now,
                assumedHbO2Micromolar: 42, assumedHbRMicromolar: 18
            )
            XCTAssertThrowsError(try OpticalCalibrationStore.save(partial, for: .museFNIRS))
            UserDefaults.standard.set(Data("corrupt".utf8), forKey: OpticalCalibrationStore.key(for: .muse))
            XCTAssertThrowsError(try OpticalCalibrationStore.load(for: .muse))
        }
    }

    func testPreviouslySharedMendiOverrideMigratesToBrainRecorderOnly() throws {
        try withDefaults {
            var mendi = try XCTUnwrap(OpticalCalibrationStore.load(for: .mendiNIRS))
            mendi.identifier = "legacy-shared-mendi-override"
            try OpticalCalibrationStore.save(mendi, for: .mendiNIRS)

            let migrated = try XCTUnwrap(OpticalCalibrationStore.load(for: .mendiSereniBrain))
            XCTAssertEqual(migrated.identifier, mendi.identifier)
            XCTAssertNotNil(UserDefaults.standard.data(forKey: OpticalCalibrationStore.key(for: .mendiSereniBrain)))
            XCTAssertEqual(try OpticalCalibrationStore.load(for: .mendiNIRS)?.identifier, mendi.identifier)
        }
    }

    private func syntheticColumns(device: CaptureDevice, calibration: ProvisionalOpticalCalibration) throws -> [String: [Double]] {
        let rate = device.usesMuseKit ? 64.0 : 31.2
        let times = (0..<Int(rate * 30)).map { Double($0) / rate }
        var columns = ["time": times]
        let determinant = -7.6605 * -3.3370 - 33.6893 * 8.7706
        let scale = 1e6 / 16.8
        let mendiExtinction = [
            660: (-3.3370 / determinant * scale, -33.6893 / determinant * scale),
            805: (-8.7706 / determinant * scale, -7.6605 / determinant * scale)
        ]
        let wavelengths = device.usesMuseKit ? [730, 850] : [660, 805]
        for wavelength in wavelengths {
            let coefficients: (Double, Double)
            if device.usesMuseKit {
                let value = try XCTUnwrap(MuseBeerLambertConstants.extinctionCoefficients[Double(wavelength)])
                coefficients = (value.hbo2 * log(10), value.hbr * log(10))
            } else {
                coefficients = try XCTUnwrap(mendiExtinction[wavelength])
            }
            let absorption = 42e-6 * coefficients.0 + 18e-6 * coefficients.1
            let slope = 1 / (3 * (try XCTUnwrap(calibration.scattering(for: wavelength)) + absorption))
            let short = times.map { 100_000 * (1 + 0.01 * sin(2 * .pi * 1.2 * $0) + 0.0001 * sin(2 * .pi * 5 * $0)) }
            let long = short.map { $0 * exp(-2 * slope) }
            for side in ["left", "right"] {
                if device.usesMuseKit {
                    columns["OPTICS_SHORT_\(side.uppercased())_\(wavelength)"] = short
                    columns["OPTICS_LONG_\(side.uppercased())_\(wavelength)"] = long
                } else {
                    columns["uncorrected_\(wavelength)_\(side)"] = long
                    columns["ambient_\(side)"] = Array(repeating: 0, count: times.count)
                }
            }
            if !device.usesMuseKit {
                columns["uncorrected_\(wavelength)_short"] = short
                columns["ambient_short"] = Array(repeating: 0, count: times.count)
            }
        }
        if device.usesMuseKit {
            for side in ["LEFT", "RIGHT"] {
                columns["OPTICS_SHORT_\(side)_660"] = times.map { 50_000 * (1 + 0.01 * sin(2 * .pi * 1.2 * $0)) }
            }
        } else {
            for side in ["left", "right", "short"] {
                columns["hbo_\(side)"] = times.map { 0.4 * sin(2 * .pi * 1.2 * $0) }
                columns["hbr_\(side)"] = times.map { 0.1 * sin(2 * .pi * 1.2 * $0) }
            }
        }
        return columns
    }

    func testBothLiveAnalysisPathsUseCorrectOpticalCalibrationWithoutChangingFlow() throws {
        try withDefaults {
            for device in [CaptureDevice.museFNIRS, .mendiNIRS] {
                let calibration = try XCTUnwrap(OpticalCalibrationStore.load(for: device))
                let columns = try syntheticColumns(device: device, calibration: calibration)
                let before = try SessionSummaryAnalyzer.analyzeLive(device: device, nirsColumns: columns, eegColumns: nil, duration: 30)
                XCTAssertEqual(try XCTUnwrap(before.hbo2Micromolar), 42, accuracy: 1e-5)
                XCTAssertEqual(try XCTUnwrap(before.hbrMicromolar), 18, accuracy: 1e-5)
                XCTAssertEqual(try XCTUnwrap(before.tissueOxygenSaturationPercent), 70, accuracy: 1e-5)
                XCTAssertEqual(before.opticalCalibration?.identifier, calibration.identifier)
                var override = calibration
                override.identifier = "synthetic-custom"
                try OpticalCalibrationStore.save(override, for: device)
                let after = try SessionSummaryAnalyzer.analyzeLive(device: device, nirsColumns: columns, eegColumns: nil, duration: 30)
                XCTAssertEqual(after.opticalCalibration?.identifier, override.identifier)
                XCTAssertEqual(after.cerebralBloodFlowAU, before.cerebralBloodFlowAU)
                XCTAssertEqual(after.bloodOxygenSaturationPercent, before.bloodOxygenSaturationPercent)
                XCTAssertEqual(after.heartRateBPM, before.heartRateBPM)
                XCTAssertEqual(after.hrvRMSSDMilliseconds, before.hrvRMSSDMilliseconds)
                XCTAssertEqual(SessionSummaryMetrics.museFlowScale, 1_444_926.1583620273)
                XCTAssertEqual(SessionSummaryMetrics.museFlowOffset, 2.8257983396220046)
            }
        }
    }

    func testSavedHistoricalValuesAreNotRecalibratedAndNewSnapshotsRoundTrip() throws {
        try withDefaults {
            let oldJSON = #"{"schemaVersion":3,"tissueOxygenSaturationPercent":60,"hbo2Micromolar":190,"hbrMicromolar":126,"cerebralBloodFlowAU":1.5}"#
            let historical = RecordingSession(
                profileID: UUID(), device: .museFNIRSEEG, startedAt: .distantPast,
                durationSeconds: 120, qualityPassed: true, qualityWarning: "", summaryMetricsJSON: oldJSON
            )
            XCTAssertNil(historical.summaryMetrics?.opticalCalibration)
            XCTAssertEqual(historical.summaryMetrics?.hbo2Micromolar, 190)
            let calibration = try XCTUnwrap(OpticalCalibrationStore.load(for: .museFNIRS))
            let fresh = SessionSummaryMetrics(
                tissueOxygenSaturationPercent: 70, cerebralBloodFlowAU: 1.5,
                hbo2Micromolar: 42, hbrMicromolar: 18, opticalCalibration: calibration
            )
            let saved = try JSONEncoder().encode(fresh)
            var replacement = calibration
            replacement.identifier = "later-calibration"
            try OpticalCalibrationStore.save(replacement, for: .museFNIRS)
            let reread = try JSONDecoder().decode(SessionSummaryMetrics.self, from: saved)
            XCTAssertEqual(reread.opticalCalibration?.identifier, calibration.identifier)
            XCTAssertEqual(reread.opticalCalibration?.scatteringByWavelength, calibration.scatteringByWavelength)
            XCTAssertEqual(reread.usingCurrentFlowScale(for: .muse).cerebralBloodFlowAU, 1.5)
            XCTAssertEqual(historical.summaryMetricsJSON, oldJSON)
            XCTAssertEqual(historical.summaryMetrics?.tissueOxygenSaturationPercent, 60)
            XCTAssertEqual(historical.summaryMetrics?.hbo2Micromolar, 190)
        }
    }
}
