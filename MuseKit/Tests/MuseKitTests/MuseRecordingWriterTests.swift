import XCTest
@testable import MuseKit

final class MuseRecordingWriterTests: XCTestCase {
    private func makeWriter() throws -> MuseRecordingWriter {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        return try MuseRecordingWriter(baseDirectory: tempDir, sessionName: "Muse_TestTask")
    }

    private func eegBatch() -> MuseDecodedBatch {
        let labels = MuseChannelLabels.eeg
        let sample = MuseTimestampedSample(time: 0.0, values: [Float](repeating: 1.0, count: labels.count))
        return MuseDecodedBatch(sensorType: .eeg, channelLabels: labels, samples: [sample])
    }

    private func opticsBatch() -> MuseDecodedBatch {
        let labels = ["OPTICS_LO_NIR"]
        let sample = MuseTimestampedSample(time: 0.0, values: [1.0])
        return MuseDecodedBatch(sensorType: .optics, channelLabels: labels, samples: [sample])
    }

    private func batteryBatch() -> MuseDecodedBatch {
        let sample = MuseTimestampedSample(time: 0.0, values: [0.5])
        return MuseDecodedBatch(sensorType: .battery, channelLabels: ["BATTERY"], samples: [sample])
    }

    func testWritesAllModalitiesByDefault() throws {
        let writer = try makeWriter()
        writer.write(batches: [eegBatch(), opticsBatch()])
        writer.close()

        XCTAssertTrue(FileManager.default.fileExists(atPath: writer.sessionDirectoryURL.appendingPathComponent("eeg.csv").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: writer.sessionDirectoryURL.appendingPathComponent("optics.csv").path))
    }

    func testEnabledSensorTypesSkipsDisabledModalities() throws {
        let writer = try makeWriter()
        writer.enabledSensorTypes = [.eeg] // NIRS/Accel disabled for this task.
        writer.write(batches: [eegBatch(), opticsBatch(), batteryBatch()])
        writer.close()

        let eegPath = writer.sessionDirectoryURL.appendingPathComponent("eeg.csv").path
        let opticsPath = writer.sessionDirectoryURL.appendingPathComponent("optics.csv").path
        let batteryPath = writer.sessionDirectoryURL.appendingPathComponent("battery.csv").path

        XCTAssertTrue(FileManager.default.fileExists(atPath: eegPath), "Enabled modality should still be written.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: opticsPath), "Disabled modality should not create a file.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: batteryPath), "Battery should always be written regardless of enabledSensorTypes.")
    }

    func testRecordEventWritesThreeColumnTSVWithType() throws {
        let writer = try makeWriter()
        writer.recordEvent(label: "Congruent", type: "start")
        writer.recordEvent(label: "Congruent", type: "end")
        writer.recordEvent(label: "Feedback", type: "duration=2.5")
        writer.recordEvent(label: "customEvent") // plain mark, no type
        writer.close()

        let contents = try String(contentsOf: writer.sessionDirectoryURL.appendingPathComponent("events.tsv"), encoding: .utf8)
        let lines = contents.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        XCTAssertEqual(lines.first, "time\tlabel\ttype")
        XCTAssertTrue(lines[1].hasSuffix("\tCongruent\tstart"))
        XCTAssertTrue(lines[2].hasSuffix("\tCongruent\tend"))
        XCTAssertTrue(lines[3].hasSuffix("\tFeedback\tduration=2.5"))
        XCTAssertTrue(lines[4].hasSuffix("\tcustomEvent\t"))
    }
}
