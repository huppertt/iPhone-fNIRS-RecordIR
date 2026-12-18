import XCTest
@testable import MuseKit

final class MuseTaskConfigurationTests: XCTestCase {
    func testDefaultConfigurationEnablesEverythingWithNoExpectedEvents() {
        let config = MuseTaskConfiguration.default
        XCTAssertEqual(config.record, .allEnabled)
        XCTAssertTrue(config.enableRealtimeProcessing)
        XCTAssertTrue(config.enableNeuroFeedback)
        XCTAssertEqual(config.expectedEvents, [])
        XCTAssertEqual(config.glmQ, 0)
        XCTAssertEqual(config.description, "")
    }

    func testDecodingMissingFileFallsBackToDefault() {
        let missingURL = URL(fileURLWithPath: "/tmp/does-not-exist-\(UUID().uuidString).json")
        XCTAssertEqual(MuseTaskConfiguration.load(from: missingURL), .default)
    }

    func testDecodingMalformedJSONFallsBackToDefault() {
        let data = Data("{not valid json".utf8)
        XCTAssertEqual(MuseTaskConfiguration.decode(from: data), .default)
    }

    func testDecodingFullSidecarMatchesAllFields() {
        let json = """
        {
          "record": {"NIRS": false, "EEG": true, "Accel": false},
          "enable_realtime_processing": false,
          "enable_neuro_feedback": false,
          "expected_events": ["Congruent", "Incongruent"],
          "glm_Q": 0.05,
          "Description": "A test task description"
        }
        """
        let config = MuseTaskConfiguration.decode(from: Data(json.utf8))
        XCTAssertEqual(config.record, MuseRecordFlags(nirs: false, eeg: true, accel: false))
        XCTAssertFalse(config.enableRealtimeProcessing)
        XCTAssertFalse(config.enableNeuroFeedback)
        XCTAssertEqual(config.expectedEvents, ["Congruent", "Incongruent"])
        XCTAssertEqual(config.glmQ, 0.05)
        XCTAssertEqual(config.description, "A test task description")
    }

    func testDecodingPartialRecordDictFillsMissingModalitiesWithDefaults() {
        let json = """
        { "record": {"EEG": false} }
        """
        let config = MuseTaskConfiguration.decode(from: Data(json.utf8))
        XCTAssertEqual(config.record, MuseRecordFlags(nirs: true, eeg: false, accel: true))
        XCTAssertTrue(config.enableRealtimeProcessing)
        XCTAssertTrue(config.enableNeuroFeedback)
        XCTAssertEqual(config.expectedEvents, [])
    }

    func testDecodingEmptyObjectFallsBackToDefault() {
        XCTAssertEqual(MuseTaskConfiguration.decode(from: Data("{}".utf8)), .default)
    }

    func testEnabledSensorTypesReflectsRecordFlags() {
        let flags = MuseRecordFlags(nirs: true, eeg: false, accel: true)
        XCTAssertEqual(flags.enabledSensorTypes, [.optics, .accGyro])
    }

    func testAllEnabledIncludesAllThreeUserFacingSensorTypes() {
        XCTAssertEqual(MuseRecordFlags.allEnabled.enabledSensorTypes, [.optics, .eeg, .accGyro])
    }
}
