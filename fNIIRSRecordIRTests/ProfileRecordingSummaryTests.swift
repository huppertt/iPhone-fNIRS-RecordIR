import XCTest
import SwiftData
@testable import fNIIRSRecordIR

@MainActor
final class ProfileRecordingSummaryTests: XCTestCase {
    private var calendar: Calendar {
        var result = Calendar(identifier: .gregorian)
        result.timeZone = TimeZone(secondsFromGMT: 0)!
        return result
    }

    func testTotalsCountScansAndDistinctDaysWithoutDoubleCounting() async throws {
        let now = try date(2026, 11, 4)
        let yesterday = try date(2026, 11, 3)
        let records = [
            scan(now, duration: 60, kind: .live),
            scan(now, duration: 120, kind: .quick),
            scan(yesterday, duration: 90, kind: .cognitive),
            scan(yesterday, duration: 30, kind: .cognitive, device: .cognitiveOnly),
        ]
        let summary = ProfileRecordingSummary(recordings: records, now: now, calendar: calendar)
        XCTAssertEqual(summary.totalScans, 4)
        XCTAssertEqual(summary.totalSeconds, 300)
        XCTAssertEqual(summary.activeDays, 2)
        XCTAssertEqual(summary.liveScans, 1)
        XCTAssertEqual(summary.quickScans, 1)
        XCTAssertEqual(summary.cognitiveWithDevice, 1)
        XCTAssertEqual(summary.cognitiveWithoutDevice, 1)
        XCTAssertEqual(summary.streakDays, 2)
        XCTAssertTrue(summary.recordedToday)
        XCTAssertTrue(summary.streakMessage.contains("tomorrow"))
    }

    func testYesterdayStreakCountsDeviceFreeTasksAndEncouragesToday() async throws {
        let records = try [2, 3].map {
            scan(try date(2026, 11, $0), duration: 30, kind: .cognitive, device: .cognitiveOnly)
        }
        let summary = ProfileRecordingSummary(recordings: records, now: try date(2026, 11, 4), calendar: calendar)
        XCTAssertEqual(summary.streakDays, 2)
        XCTAssertFalse(summary.recordedToday)
        XCTAssertTrue(summary.streakMessage.contains("Record today"))
        XCTAssertTrue(summary.streakMessage.contains("without a device"))
    }

    func testMissingYesterdayBreaksStreakAndEmptyProfileStartsAtZero() async throws {
        let now = try date(2026, 11, 4)
        let older = scan(try date(2026, 11, 2), duration: 120, kind: .quick)
        let broken = ProfileRecordingSummary(recordings: [older], now: now, calendar: calendar)
        XCTAssertEqual(broken.streakDays, 0)
        let today = ProfileRecordingSummary(recordings: [older, scan(now)], now: now, calendar: calendar)
        XCTAssertEqual(today.streakDays, 1)
        let empty = ProfileRecordingSummary(recordings: [], now: now, calendar: calendar)
        XCTAssertEqual(empty.totalScans, 0)
        XCTAssertEqual(empty.totalSeconds, 0)
        XCTAssertEqual(empty.activeDays, 0)
        XCTAssertEqual(empty.streakDays, 0)
        XCTAssertTrue(empty.streakMessage.contains("start a new streak"))
    }

    func testCalendarDayStreakCrossesDaylightSavingAndMonthBoundary() async throws {
        var local = Calendar(identifier: .gregorian)
        local.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let dates = try [(2026, 10, 31), (2026, 11, 1), (2026, 11, 2)].map { year, month, day in
            try XCTUnwrap(local.date(from: DateComponents(year: year, month: month, day: day, hour: 12)))
        }
        let records = dates.map { scan($0) }
        let now = try XCTUnwrap(dates.last)
        let summary = ProfileRecordingSummary(recordings: records, now: now, calendar: local)
        XCTAssertEqual(summary.streakDays, 3)
        XCTAssertEqual(summary.activeDays, 3)
    }

    func testLegacyClassificationIsEstimatedAndExplicitTypeWins() async throws {
        let now = try date(2026, 11, 4)
        let legacyQuick = scan(now, duration: 120, kind: nil)
        let legacyLive = scan(now, duration: 60, kind: nil)
        let actualLive = scan(now, duration: 120, kind: .live)
        let legacyCognitive = scan(now, duration: 120, kind: nil)
        legacyCognitive.nBackTaskJSON = "{}"
        let summary = ProfileRecordingSummary(
            recordings: [legacyQuick, legacyLive, actualLive, legacyCognitive], now: now, calendar: calendar
        )
        XCTAssertEqual(summary.liveScans, 2)
        XCTAssertEqual(summary.estimatedLiveScans, 1)
        XCTAssertEqual(summary.quickScans, 1)
        XCTAssertEqual(summary.estimatedQuickScans, 1)
        XCTAssertEqual(summary.cognitiveWithDevice, 1)
        XCTAssertFalse(legacyCognitive.recordingClassification.estimated)
        XCTAssertEqual(summary.unclassifiedScans, 0)
    }

    func testRecordingKindPersistsAndOptionalJSONMetadataIsBackwardCompatible() async throws {
        let container = try ModelContainer(
            for: RecordingSession.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = ModelContext(container)
        let record = scan(try date(2026, 11, 4), kind: .live)
        context.insert(record)
        try context.save()
        let saved = try XCTUnwrap(ModelContext(container).fetch(FetchDescriptor<RecordingSession>()).first)
        XCTAssertEqual(saved.recordingKindRawValue, RecordingKind.live.rawValue)
        XCTAssertFalse(saved.recordingClassification.estimated)

        let file = RecordingDataFile(
            sessionID: record.id, profileID: record.profileID, profileName: "Synthetic test",
            device: .museFNIRSEEG, startedAt: record.startedAt, completedAt: record.startedAt,
            durationSeconds: 120, qualityPassed: true, qualityWarning: "",
            nirs: nil, eeg: nil, recordingKind: .quick
        )
        let encoded = try JSONEncoder().encode(file)
        XCTAssertEqual(try JSONDecoder().decode(RecordingDataFile.self, from: encoded).recordingKind, .quick)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "recordingKind")
        let legacyData = try JSONSerialization.data(withJSONObject: legacy)
        XCTAssertNil(try JSONDecoder().decode(RecordingDataFile.self, from: legacyData).recordingKind)
    }

    func testDurationFormattingIncludesHours() async {
        XCTAssertEqual(ProfileRecordingSummary.formattedDuration(3_661), "1 hr 1 min 1 sec")
        XCTAssertEqual(ProfileRecordingSummary.formattedDuration(0), "0 sec")
        XCTAssertEqual(ProfileRecordingSummary.formattedDuration(120), "2 min 0 sec")
    }

    private func date(_ year: Int, _ month: Int, _ day: Int) throws -> Date {
        try XCTUnwrap(calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12)))
    }

    private func scan(
        _ date: Date, duration: Double = 60,
        kind: RecordingKind? = .live, device: CaptureDevice = .museFNIRSEEG
    ) -> RecordingSession {
        RecordingSession(
            profileID: UUID(), device: device, startedAt: date, durationSeconds: duration,
            qualityPassed: true, qualityWarning: "", recordingKind: kind
        )
    }
}
