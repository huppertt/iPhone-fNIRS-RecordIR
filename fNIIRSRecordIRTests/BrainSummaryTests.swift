import XCTest
@testable import fNIIRSRecordIR

@MainActor
final class BrainSummaryTests: XCTestCase {
    func testLegacyMuseFlowIsScaledOnceAndOtherMetricsAreUnchanged() async throws {
        let legacy = try JSONDecoder().decode(SessionSummaryMetrics.self, from: Data("""
            {"schemaVersion":1,"cerebralBloodFlowAU":0.0000001,
             "heartRateBPM":65,"tissueOxygenSaturationPercent":60,
             "hbo2Micromolar":42,"hbrMicromolar":18,"alphaToDeltaRatio":2,"betaToDeltaRatio":4}
            """.utf8))
        let scaled = legacy.usingCurrentFlowScale(for: .museFNIRSEEG)
        XCTAssertEqual(try XCTUnwrap(scaled.cerebralBloodFlowAU), SessionSummaryMetrics.normalizedMuseFlow(1e-7), accuracy: 1e-12)
        XCTAssertEqual(scaled.schemaVersion, SessionSummaryMetrics.currentSchemaVersion)
        XCTAssertEqual(scaled.usingCurrentFlowScale(for: .museFNIRSEEG).cerebralBloodFlowAU, scaled.cerebralBloodFlowAU)
        XCTAssertEqual(scaled.heartRateBPM, legacy.heartRateBPM)
        XCTAssertEqual(scaled.hbo2Micromolar, legacy.hbo2Micromolar)
        XCTAssertEqual(scaled.hbrMicromolar, legacy.hbrMicromolar)
        XCTAssertEqual(scaled.tissueOxygenSaturationPercent, legacy.tissueOxygenSaturationPercent)
        XCTAssertEqual(scaled.alphaBetaRatio, 0.5)
        XCTAssertEqual(legacy.usingCurrentFlowScale(for: .mendiNIRS).cerebralBloodFlowAU, legacy.cerebralBloodFlowAU)
    }

    func testRecordingModelNormalizesOlderMuseSummariesForReview() async throws {
        let recording = RecordingSession(
            profileID: UUID(), device: .museFNIRSEEG, startedAt: .now, durationSeconds: 30,
            qualityPassed: true, qualityWarning: "",
            summaryMetricsJSON: #"{"schemaVersion":1,"cerebralBloodFlowAU":0.000000786}"#
        )
        XCTAssertEqual(try XCTUnwrap(recording.summaryMetrics?.cerebralBloodFlowAU), SessionSummaryMetrics.normalizedMuseFlow(0.000000786), accuracy: 1e-9)
        XCTAssertEqual(recording.summaryMetrics?.schemaVersion, SessionSummaryMetrics.currentSchemaVersion)
    }

    func testTransitionalMuseScaleAndCurrentScaleDoNotCauseDoubleScaling() async throws {
        let transitional = try JSONDecoder().decode(SessionSummaryMetrics.self, from: Data(
            #"{"schemaVersion":2,"cerebralBloodFlowAU":25.7}"#.utf8
        ))
        let current = transitional.usingCurrentFlowScale(for: .museFNIRSEEG)
        XCTAssertEqual(try XCTUnwrap(current.cerebralBloodFlowAU), SessionSummaryMetrics.normalizedMuseFlow(25.7 / 10_000_000), accuracy: 1e-9)
        XCTAssertEqual(current.usingCurrentFlowScale(for: .museFNIRSEEG).cerebralBloodFlowAU, current.cerebralBloodFlowAU)
        XCTAssertEqual(SessionSummaryMetrics(cerebralBloodFlowAU: 1).usingCurrentFlowScale(for: .museFNIRSEEG).cerebralBloodFlowAU, 1)
    }

    func testGlobalFlowHarmonizationMigratesVersionThreeOnceAndLeavesMendiAndOtherValuesAlone() throws {
        let optical = try OpticalCalibrationStore.load(for: .museFNIRS)
        let data = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 3, "cerebralBloodFlowAU": 1.1630389359963709,
            "heartRateBPM": 70, "tissueOxygenSaturationPercent": 61,
            "hbo2Micromolar": 190, "hbrMicromolar": 126
        ])
        let old = try JSONDecoder().decode(SessionSummaryMetrics.self, from: data)
        for device in [CaptureDevice.muse, .museFNIRS, .museFNIRSEEG] {
            let current = old.usingCurrentFlowScale(for: device)
            XCTAssertEqual(try XCTUnwrap(current.cerebralBloodFlowAU), SessionSummaryMetrics.normalizedMuseFlow(1.1630389359963709 / 1_000_000), accuracy: 1e-10)
            XCTAssertEqual(current.usingCurrentFlowScale(for: device).cerebralBloodFlowAU, current.cerebralBloodFlowAU)
            XCTAssertEqual(current.hbo2Micromolar, old.hbo2Micromolar)
            XCTAssertEqual(current.hbrMicromolar, old.hbrMicromolar)
            XCTAssertEqual(current.tissueOxygenSaturationPercent, old.tissueOxygenSaturationPercent)
            XCTAssertEqual(current.heartRateBPM, old.heartRateBPM)
            let reread = try JSONDecoder().decode(SessionSummaryMetrics.self, from: JSONEncoder().encode(current))
            XCTAssertEqual(reread.usingCurrentFlowScale(for: device).cerebralBloodFlowAU, current.cerebralBloodFlowAU)
        }
        XCTAssertEqual(old.usingCurrentFlowScale(for: .mendiNIRS).cerebralBloodFlowAU, old.cerebralBloodFlowAU)
        let fresh = SessionSummaryMetrics(cerebralBloodFlowAU: 4.7, opticalCalibration: optical)
        XCTAssertEqual(fresh.usingCurrentFlowScale(for: .muse).opticalCalibration?.identifier, optical?.identifier)
        XCTAssertEqual(fresh.usingCurrentFlowScale(for: .muse).cerebralBloodFlowAU, 4.7)
    }

    func testMeanVarianceNormalizationMatchesBothMoments() throws {
        let museMean = 1.4856976290719508
        let museVariance = 0.5065036983828667
        let targetMean = 4.9725217072845105
        let targetVariance = 1.0574842985063575
        let deviation = sqrt(museVariance / 2)
        let values = [museMean - deviation, museMean + deviation].map {
            SessionSummaryMetrics.normalizedMuseFlow($0 / 1_000_000)
        }
        let mean = values.reduce(0, +) / Double(values.count)
        let variance = values.reduce(0) { $0 + pow($1 - mean, 2) } / Double(values.count - 1)
        XCTAssertEqual(mean, targetMean, accuracy: 1e-12)
        XCTAssertEqual(variance, targetVariance, accuracy: 1e-12)
        XCTAssertEqual(SessionSummaryMetrics.normalizedMuseFlow(0), SessionSummaryMetrics.museFlowOffset)
    }

    func testEveryLegacyFlowSchemaConvertsToAffineUnitsExactlyOnce() throws {
        let calibration = try XCTUnwrap(OpticalCalibrationStore.load(for: .museFNIRS))
        let originalProxy = 1.4856976290719508 / 1_000_000
        for (version, scale) in [(1, 1.0), (2, 10_000_000.0), (3, 1_000_000.0), (4, 4_097_120.1730943574)] {
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(
                SessionSummaryMetrics(cerebralBloodFlowAU: originalProxy * scale, opticalCalibration: calibration)
            )) as? [String: Any])
            json["schemaVersion"] = version
            let data = try JSONSerialization.data(withJSONObject: json)
            let legacy = try JSONDecoder().decode(SessionSummaryMetrics.self, from: data)
            let migrated = legacy.usingCurrentFlowScale(for: .museFNIRSEEG)
            XCTAssertEqual(try XCTUnwrap(migrated.cerebralBloodFlowAU), 4.9725217072845105, accuracy: 1e-12)
            XCTAssertEqual(migrated.schemaVersion, 5)
            XCTAssertEqual(migrated.opticalCalibration?.scatteringByWavelength, calibration.scatteringByWavelength)
            let saved = try JSONDecoder().decode(SessionSummaryMetrics.self, from: JSONEncoder().encode(migrated))
            XCTAssertEqual(saved.usingCurrentFlowScale(for: .muse).cerebralBloodFlowAU, migrated.cerebralBloodFlowAU)
            json.removeValue(forKey: "cerebralBloodFlowAU")
            let missing = try JSONDecoder().decode(SessionSummaryMetrics.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertNil(missing.usingCurrentFlowScale(for: .muse).cerebralBloodFlowAU)
        }
    }

    func testAbsoluteBrainIntensityIsMonotonicAndMissingDataIsNotColored() async throws {
        for measurement in BrainSummaryMeasurement.allCases {
            XCTAssertNil(measurement.level(for: nil))
            XCTAssertNil(measurement.level(for: .nan))
            XCTAssertNil(measurement.level(for: -1))
            let lowValue = measurement == .flow ? SessionSummaryMetrics.normalizedMuseFlow(0.1e-6) : 0.1
            let highValue = measurement == .flow ? SessionSummaryMetrics.normalizedMuseFlow(1e-6) : 1
            let low = try XCTUnwrap(measurement.level(for: lowValue))
            let high = try XCTUnwrap(measurement.level(for: highValue))
            XCTAssertLessThan(low, high)
            XCTAssertGreaterThanOrEqual(low, 0)
            XCTAssertLessThanOrEqual(high, 1)
        }
        XCTAssertEqual(BrainSummaryMeasurement.tissueOxygen.level(for: 60), 0.6)
        XCTAssertEqual(try XCTUnwrap(BrainSummaryMeasurement.flow.level(for: SessionSummaryMetrics.normalizedMuseFlow(1e-6))), 0.5, accuracy: 1e-12)
        XCTAssertEqual(BrainSummaryMeasurement.eeg.level(for: 1), 0.5)
    }

    func testFlowGraphicsPreserveOriginalMuseIntensityAcrossNormalizedRange() throws {
        for originalValue in [0.0, 0.1, 0.5, 1, 2, 5, 20] {
            let normalized = SessionSummaryMetrics.normalizedMuseFlow(originalValue / 1_000_000)
            XCTAssertEqual(
                try XCTUnwrap(BrainSummaryMeasurement.flow.level(for: normalized)),
                originalValue / (originalValue + 1), accuracy: 1e-12
            )
        }
        XCTAssertEqual(BrainSummaryMeasurement.flow.level(for: 0), 0)
        XCTAssertEqual(BrainSummaryMeasurement.flow.level(for: 2), 0)
        XCTAssertNil(BrainSummaryMeasurement.flow.level(for: nil))
    }

    func testFlowFormattingDoesNotRoundSmallNonzeroValuesToZero() async {
        XCTAssertEqual(BrainValueFormatting.string(1, suffix: "a.u."), "1.0 a.u.")
        XCTAssertNotEqual(BrainValueFormatting.string(1e-7, suffix: "a.u."), "0.0 a.u.")
        XCTAssertEqual(BrainValueFormatting.string(0, suffix: "a.u."), "0.0 a.u.")
        XCTAssertEqual(BrainValueFormatting.string(nil, suffix: "a.u."), "—")
        XCTAssertEqual(BrainSummaryMeasurement.eeg.formatted(0.234), "0.23 ratio")
    }

    func testAlphaBetaRatioRequiresValidDenominator() async {
        XCTAssertNil(SessionSummaryMetrics(alphaToDeltaRatio: 1, betaToDeltaRatio: 0).alphaBetaRatio)
        XCTAssertNil(SessionSummaryMetrics(alphaToDeltaRatio: .nan, betaToDeltaRatio: 1).alphaBetaRatio)
        XCTAssertEqual(SessionSummaryMetrics(alphaToDeltaRatio: 2, betaToDeltaRatio: 4).alphaBetaRatio, 0.5)
    }

    func testStackHasTwoBrainsWithoutEEGAndThreeWithEEG() async {
        XCTAssertEqual(BrainSummaryMeasurement.forDevice(.mendiNIRS), [.flow, .tissueOxygen])
        XCTAssertEqual(BrainSummaryMeasurement.forDevice(.museFNIRSEEG), [.flow, .tissueOxygen, .eeg])
    }

    func testEEGQualityFailureIsNotZeroActivityOrFailureOfOtherModality() async throws {
        let rejected = RecordingSession(
            profileID: UUID(), device: .museFNIRSEEG, startedAt: .now, durationSeconds: 120,
            qualityPassed: true, qualityWarning: "", eegFilePath: "/synthetic/session.json",
            summaryMetricsJSON: #"{"schemaVersion":3,"eegArtifactFraction":0.9}"#
        )
        XCTAssertTrue(try XCTUnwrap(rejected.eegUnavailableMessage).contains("did not pass quality checks"))
        rejected.summaryMetricsJSON = #"{"schemaVersion":3,"alphaToDeltaRatio":0,"betaToDeltaRatio":1}"#
        rejected.qualityPassed = false
        XCTAssertNil(rejected.eegUnavailableMessage)
        XCTAssertEqual(rejected.summaryMetrics?.alphaBetaRatio, 0)
        rejected.summaryMetricsJSON = nil
        rejected.summaryError = "Analysis error"
        XCTAssertTrue(try XCTUnwrap(rejected.eegUnavailableMessage).contains("analysis"))
        rejected.eegFilePath = nil
        XCTAssertEqual(rejected.eegUnavailableMessage, "No EEG samples were recorded.")
        rejected.deviceRawValue = CaptureDevice.mendiNIRS.rawValue
        XCTAssertEqual(rejected.eegUnavailableMessage, "EEG was not collected.")
    }

    func testRejectedEEGEpochsRetainRejectionFractionWithoutInventingBandValues() async throws {
        let values = Array(repeating: 730.0, count: 768)
        let metrics = try SessionSummaryAnalyzer.analyzeLive(
            device: .museEEG, nirsColumns: nil,
            eegColumns: [
                "time": (0..<768).map { Double($0) / 256 },
                "EEG_AF7": values, "EEG_AF8": values, "EEG_TP9": values, "EEG_TP10": values,
            ],
            duration: 3
        )
        XCTAssertNil(metrics.alphaToDeltaRatio)
        XCTAssertNil(metrics.betaToDeltaRatio)
        XCTAssertNil(metrics.alphaBetaRatio)
        XCTAssertEqual(metrics.eegArtifactFraction, 1)
    }
}
