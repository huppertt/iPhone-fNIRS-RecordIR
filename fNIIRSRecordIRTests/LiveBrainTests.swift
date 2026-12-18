import XCTest
import SwiftData
@testable import fNIIRSRecordIR

@MainActor
final class LiveBrainTests: XCTestCase {
    func testEEGQualityIsInvariantToMuseDCOffset() async {
        let signal = (0..<256).map { 10 * sin(2 * Double.pi * 10 * Double($0) / 256) }
        XCTAssertTrue(SessionSummaryAnalyzer.isUsableEEGEpoch(signal, usesMicrovolts: true))
        XCTAssertTrue(SessionSummaryAnalyzer.isUsableEEGEpoch(signal.map { $0 + 730 }, usesMicrovolts: true))
        XCTAssertFalse(SessionSummaryAnalyzer.isUsableEEGEpoch(Array(repeating: 730, count: 256), usesMicrovolts: true))
        XCTAssertFalse(SessionSummaryAnalyzer.isUsableEEGEpoch(signal.map { $0 * 20 + 730 }, usesMicrovolts: true))
    }

    func testMuseTransientAndNonfiniteSamplesAreStillRejected() async {
        var signal = (0..<256).map { 10 * sin(2 * Double.pi * 10 * Double($0) / 256) + 730 }
        signal[120] += 300
        XCTAssertFalse(SessionSummaryAnalyzer.isUsableEEGEpoch(signal, usesMicrovolts: true))
        signal[120] = .nan
        XCTAssertFalse(SessionSummaryAnalyzer.isUsableEEGEpoch(signal, usesMicrovolts: true))
    }

    func testPausedSegmentsPreserveSamplesAndMonotonicTimes() async throws {
        var recording = LiveBrainRecording()
        try recording.append(nirs: ["time": [100, 100.5, 101], "signal": [1, 2, 3]], eeg: nil, offset: 0)
        try recording.append(nirs: ["time": [400, 400.5, 401], "signal": [4, 5, 6]], eeg: nil, offset: 1)
        XCTAssertEqual(recording.nirs?.columns["signal"], [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(recording.nirs?.timeSeconds, [0, 0.5, 1, 1.5, 2, 2.5])
        XCTAssertEqual(recording.nirs?.sampleRateHz, 2)
    }

    func testInvalidSegmentDoesNotPartiallyAppend() async throws {
        var recording = LiveBrainRecording()
        try recording.append(nirs: ["time": [0, 1], "signal": [1, 2]], eeg: nil, offset: 0)
        XCTAssertThrowsError(try recording.append(
            nirs: ["time": [0, 1], "signal": [3, 4]],
            eeg: ["time": [0, 0], "value": [1, 2]],
            offset: 2
        ))
        XCTAssertEqual(recording.nirs?.columns["signal"], [1, 2])
        XCTAssertNil(recording.eeg)
    }

    func testChangedChannelsAndMisalignedSamplesAreRejected() async throws {
        var recording = LiveBrainRecording()
        try recording.append(nirs: ["time": [0, 1], "signal": [1, 2]], eeg: nil, offset: 0)
        XCTAssertThrowsError(try recording.append(nirs: ["time": [0, 1], "other": [3, 4]], eeg: nil, offset: 2))
        XCTAssertThrowsError(try recording.append(nirs: ["time": [0, 1], "signal": [3]], eeg: nil, offset: 2))
        XCTAssertEqual(recording.nirs?.columns["signal"], [1, 2])
    }

    func testLiveEEGRatiosAreAvailableWithADCOffset() async throws {
        let metrics = try SessionSummaryAnalyzer.analyzeLive(
            device: .museEEG, nirsColumns: nil, eegColumns: syntheticEEG(), duration: 3
        )
        XCTAssertGreaterThan(try XCTUnwrap(metrics.alphaToDeltaRatio), 0)
        XCTAssertGreaterThan(try XCTUnwrap(metrics.betaToDeltaRatio), 0)
        XCTAssertEqual(metrics.eegArtifactFraction, 0)
    }

    func testFlowScaleRespondsToRealChangesAndRetainsOnlyRecentHistory() async throws {
        var history: [Double] = []
        XCTAssertNil(LiveBrainController.flowLevel(nil, history: &history))
        XCTAssertNil(LiveBrainController.flowLevel(.nan, history: &history))
        for _ in 0..<70 {
            XCTAssertEqual(LiveBrainController.flowLevel(SessionSummaryMetrics.normalizedMuseFlow(1e-6), history: &history) ?? 0, 0.5, accuracy: 1e-12)
        }
        XCTAssertEqual(history.count, 60)
        XCTAssertGreaterThan(try XCTUnwrap(LiveBrainController.flowLevel(SessionSummaryMetrics.normalizedMuseFlow(1.1e-6), history: &history)), 0.8)
        XCTAssertLessThan(try XCTUnwrap(LiveBrainController.flowLevel(SessionSummaryMetrics.normalizedMuseFlow(0.9e-6), history: &history)), 0.2)
    }

    func testLiveFlowColorsAreInvariantToMeanVarianceDisplayNormalization() throws {
        var history: [Double] = []
        var originalHistory: [Double] = []
        for original in (0..<80).map({ 1 + 0.1 * sin(Double($0) / 5) }) {
            originalHistory.append(original)
            if originalHistory.count > 60 { originalHistory.removeFirst() }
            let center = originalHistory.reduce(0, +) / Double(originalHistory.count)
            let spread = sqrt(originalHistory.reduce(0) { $0 + pow($1 - center, 2) } / Double(originalHistory.count))
            let span = max(abs(center) * (originalHistory.count < 10 ? 0.15 : 0.02), spread * 2, 1e-8)
            let expected = min(1, max(0, 0.5 + 0.5 * (original - center) / span))
            let actual = LiveBrainController.flowLevel(SessionSummaryMetrics.normalizedMuseFlow(original / 1_000_000), history: &history)
            XCTAssertEqual(try XCTUnwrap(actual), expected, accuracy: 1e-10)
        }
    }

    func testSaveAssociatesRawDataAndSummaryWithProfileWithoutDuplicates() async throws {
        let container = try ModelContainer(
            for: RecordingSession.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = ModelContext(container)
        let profileID = UUID()
        let participantSessionID = UUID()
        var recording = LiveBrainRecording()
        try recording.append(nirs: nil, eeg: syntheticEEG(), offset: 0)
        let directory = try FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent("fNIIRSRecordings").appendingPathComponent(profileID.uuidString)
        defer {
            do { try FileManager.default.removeItem(at: directory) } catch {
                XCTFail("Could not remove synthetic recording: \(error)")
            }
        }
        for _ in 0..<2 {
            try recording.save(
                profileID: profileID, profileName: "Synthetic test", participantSessionID: participantSessionID,
                device: .museEEG, duration: 3, qualityPassed: true, qualityWarning: "", modelContext: context
            )
        }
        let reloaded = try ModelContext(container).fetch(FetchDescriptor<RecordingSession>())
        XCTAssertEqual(reloaded.count, 1)
        let saved = try XCTUnwrap(reloaded.first)
        XCTAssertEqual(saved.profileID, profileID)
        XCTAssertEqual(saved.participantSessionID, participantSessionID)
        XCTAssertEqual(saved.id, recording.id)
        XCTAssertEqual(saved.recordingClassification.kind, .live)
        XCTAssertFalse(saved.recordingClassification.estimated)
        XCTAssertNotNil(saved.summaryMetrics?.alphaToDeltaRatio)
        let raw = try RecordingDataFile.read(from: URL(fileURLWithPath: XCTUnwrap(saved.eegFilePath)))
        XCTAssertEqual(raw.eeg?.columns, recording.eeg?.columns)
        XCTAssertEqual(raw.eeg?.timeSeconds, recording.eeg?.timeSeconds)
        XCTAssertNil(raw.summaryError)
        XCTAssertEqual(raw.recordingKind, .live)
    }

    func testMalformedSegmentOffsetsAndMissingTimesAreRejected() async {
        var recording = LiveBrainRecording()
        XCTAssertThrowsError(try recording.append(nirs: ["signal": [1, 2]], eeg: nil, offset: 0))
        XCTAssertThrowsError(try recording.append(nirs: ["time": [0, 1], "signal": [1, 2]], eeg: nil, offset: .nan))
        XCTAssertThrowsError(try recording.append(nirs: ["time": [0, 1], "signal": [1, 2]], eeg: nil, offset: -1))
    }

    func testMissingModalityRetainsAvailableRawSamplesAndReportsAnalysisError() async throws {
        let container = try ModelContainer(
            for: RecordingSession.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = ModelContext(container)
        let profileID = UUID()
        var recording = LiveBrainRecording()
        try recording.append(nirs: nil, eeg: syntheticEEG(), offset: 0)
        let directory = try FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent("fNIIRSRecordings").appendingPathComponent(profileID.uuidString)
        defer {
            do { try FileManager.default.removeItem(at: directory) } catch {
                XCTFail("Could not remove synthetic recording: \(error)")
            }
        }
        try recording.save(
            profileID: profileID, profileName: "Synthetic test", participantSessionID: nil,
            device: .museFNIRSEEG, duration: 3, qualityPassed: true, qualityWarning: "", modelContext: context
        )
        let saved = try XCTUnwrap(context.fetch(FetchDescriptor<RecordingSession>()).first)
        XCTAssertFalse(saved.qualityPassed)
        XCTAssertTrue(saved.qualityWarning.contains("fNIRS"))
        XCTAssertNotNil(saved.summaryError)
        let raw = try RecordingDataFile.read(from: URL(fileURLWithPath: XCTUnwrap(saved.eegFilePath)))
        XCTAssertEqual(raw.eeg?.columns, recording.eeg?.columns)
        XCTAssertNil(raw.nirs)
        XCTAssertNotNil(raw.summaryError)
    }

    func testCSVReaderPreservesFullDataAndRejectsMalformedCompletedRows() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).csv")
        defer {
            do { try FileManager.default.removeItem(at: url) } catch {
                XCTFail("Could not remove synthetic CSV: \(error)")
            }
        }
        try "time,value\n0,1\n1,2\n2,3\n".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(try LiveBrainController.readRecentCSVColumns(at: url, windowDuration: .infinity)["value"], [1, 2, 3])
        XCTAssertEqual(try LiveBrainController.readRecentCSVColumns(at: url, windowDuration: 0.5)["value"], [3])
        try "time,value\n0,1\n1,".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(try LiveBrainController.readRecentCSVColumns(at: url, windowDuration: 30)["value"], [1])
        XCTAssertThrowsError(try LiveBrainController.readRecentCSVColumns(at: url, windowDuration: .infinity))
        try "time,value\n0,1\n1,invalid\n".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try LiveBrainController.readRecentCSVColumns(at: url, windowDuration: 30))
    }

    private func syntheticEEG() -> [String: [Double]] {
        let times = (0..<(256 * 3)).map { Double($0) / 256 }
        let values = times.map {
            730 + 5 * sin(2 * Double.pi * 2 * $0)
                + 10 * sin(2 * Double.pi * 10 * $0)
                + 3 * sin(2 * Double.pi * 20 * $0)
        }
        return [
            "time": times, "EEG_AF7": values, "EEG_AF8": values,
            "EEG_TP9": values, "EEG_TP10": values,
        ]
    }
}
