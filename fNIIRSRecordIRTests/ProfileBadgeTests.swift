import XCTest
import SwiftData
import SwiftUI
@testable import fNIIRSRecordIR

@MainActor
final class ProfileBadgeTests: XCTestCase {
    private let profileID = UUID()

    private var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(secondsFromGMT: 0)!
        return value
    }

    private func date(_ offset: Int) -> Date {
        calendar.date(byAdding: .day, value: offset, to: Date(timeIntervalSince1970: 1_700_000_000))!
    }

    private func scan(_ day: Int, kind: RecordingKind? = .quick, device: CaptureDevice = .mendiNIRS) -> RecordingSession {
        RecordingSession(
            profileID: profileID, device: device, startedAt: date(day),
            durationSeconds: 120, qualityPassed: true, qualityWarning: "", recordingKind: kind
        )
    }

    func testExactMilestonesAndNextThresholds() {
        XCTAssertEqual((0...75).filter(ProfileBadgeSummary.isMilestone), [2, 5, 10, 20, 30, 40, 50, 60, 70])
        for (count, expected) in [(0, 2), (1, 2), (2, 5), (4, 5), (5, 10), (9, 10), (10, 20), (19, 20), (20, 30), (70, 80)] {
            XCTAssertEqual(ProfileBadgeSummary.nextMilestone(after: count), expected)
        }
    }

    func testEachRecordingCategoryAndCognitiveDeviceModesCombined() {
        let records = [
            scan(0, kind: .live), scan(0, kind: .live),
            scan(0), scan(0),
            scan(0, kind: .cognitive), scan(0, kind: .cognitive, device: .cognitiveOnly)
        ]
        let summary = ProfileBadgeSummary(profileID: profileID, recordings: records, now: date(1), calendar: calendar)
        XCTAssertEqual(Set(summary.earned.map(\.category)), [.live, .quick, .cognitive])
        XCTAssertTrue(summary.earned.allSatisfy { $0.milestone == 2 })
        XCTAssertEqual(summary.progress[.recordingStreak], 1)
    }

    func testHistoricalStreakAwardsSurviveGapsAndAreNotRepeated() {
        let records = (0..<5).map { scan($0, kind: .cognitive, device: .cognitiveOnly) }
            + (10..<15).map { scan($0) } + [scan(0), scan(0)]
        let summary = ProfileBadgeSummary(profileID: profileID, recordings: records, now: date(30), calendar: calendar)
        let awards = summary.earned.filter { $0.category == .recordingStreak }
        XCTAssertEqual(awards.map(\.milestone), [2, 5])
        XCTAssertEqual(awards.map(\.earnedAt), [date(1), date(4)])
        XCTAssertEqual(summary.progress[.recordingStreak], 5)
        XCTAssertEqual(Set(summary.earned.map(\.id)).count, summary.earned.count)
    }

    func testProfileIsolationEmptyHistoryAndFutureRecordings() {
        let other = RecordingSession(
            profileID: UUID(), device: .mendiNIRS, startedAt: date(0),
            durationSeconds: 120, qualityPassed: true, qualityWarning: "", recordingKind: .quick
        )
        let summary = ProfileBadgeSummary(
            profileID: profileID, recordings: [other, scan(40)], now: date(30), calendar: calendar
        )
        XCTAssertTrue(summary.earned.isEmpty)
        XCTAssertTrue(summary.featured.isEmpty)
        XCTAssertTrue(summary.progress.values.allSatisfy { $0 == 0 })
    }

    func testEveryTenDaysBeyondThirtyAndFeaturedCategoryDiversity() {
        let records = (0..<70).map { scan($0) }
        let summary = ProfileBadgeSummary(profileID: profileID, recordings: records, now: date(80), calendar: calendar)
        XCTAssertEqual(summary.earned.filter { $0.category == .recordingStreak }.map(\.milestone), [2, 5, 10, 20, 30, 40, 50, 60, 70])
        XCTAssertEqual(summary.featured.count, 2)
        XCTAssertEqual(Set(summary.featured.map(\.category)).count, 2)
        XCTAssertTrue(summary.featured.allSatisfy { $0.milestone == 70 })
        XCTAssertEqual(summary.featured, ProfileBadgeSummary(
            profileID: profileID, recordings: records.reversed(), now: date(80), calendar: calendar
        ).featured)
    }

    func testStreakUsesCalendarDaysAcrossDaylightSaving() throws {
        var local = Calendar(identifier: .gregorian)
        local.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let dates = try [(2026, 10, 31), (2026, 11, 1), (2026, 11, 2)].map {
            try XCTUnwrap(local.date(from: DateComponents(year: $0.0, month: $0.1, day: $0.2, hour: 12)))
        }
        let records = dates.map { timestamp in
            let record = scan(0)
            record.startedAt = timestamp
            return record
        }
        let summary = ProfileBadgeSummary(profileID: profileID, recordings: records, now: try XCTUnwrap(dates.last), calendar: local)
        XCTAssertEqual(summary.progress[.recordingStreak], 3)
        XCTAssertEqual(summary.earned.filter { $0.category == .recordingStreak }.map(\.milestone), [2])
    }

    func testLegacyTypeEstimatesAndExplicitTypeOverrideUsedForBadges() {
        let records = [scan(0, kind: nil), scan(0, kind: nil), scan(0, kind: .live), scan(0, kind: .live)]
        let summary = ProfileBadgeSummary(profileID: profileID, recordings: records, now: date(1), calendar: calendar)
        XCTAssertEqual(summary.progress[.quick], 2)
        XCTAssertEqual(summary.progress[.live], 2)
        XCTAssertEqual(summary.earned.count, 2)
    }

    func testAwardsRecomputeFromSavedHistoryAfterContextReload() throws {
        let container = try ModelContainer(
            for: RecordingSession.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let context = ModelContext(container)
        for day in 0..<5 {
            context.insert(scan(day))
        }
        try context.save()
        let reloaded = ModelContext(container)
        let summary = ProfileBadgeSummary(
            profileID: profileID,
            recordings: try reloaded.fetch(FetchDescriptor<RecordingSession>()),
            now: date(30), calendar: calendar
        )
        XCTAssertEqual(summary.earned.count, 4)
        XCTAssertEqual(summary.progress[.recordingStreak], 5)
    }

    func testRenderSanitizedLiveScreenAndBadgeCollection() async throws {
        let container = try ModelContainer(
            for: ParticipantProfile.self, ParticipantSession.self, RecordingSession.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let live = LiveBrainView(
            profileID: profileID, profileName: "Demo", participantSessionID: nil, sessionDay: nil,
            device: .museFNIRSEEG, returnWelcome: {}, runAnotherScan: {}, openTrends: {}, openProfile: {},
            qualityPassed: true, qualityWarning: ""
        ).modelContainer(container).preferredColorScheme(.dark)
        try await attachScreenshot(live, name: "fNIIRSRecordIR-ActualLiveScreen")
        let summary = ProfileBadgeSummary(
            profileID: profileID, recordings: (0..<30).map { scan($0) },
            now: date(40), calendar: calendar
        )
        let collection = ScrollView {
            VStack(alignment: .leading) {
                ProfileNameLabel(name: "Demo", profileID: profileID).font(.headline)
                ProfileBadgeCollection(summary: summary)
            }.padding()
        }
        .environment(\.profileBadgeCatalog, [profileID: summary.featured])
        .background(AppPalette.background)
        .preferredColorScheme(.dark)
        try await attachScreenshot(collection, name: "fNIIRSRecordIR-Badges")
        let demo = ParticipantProfile(name: "Demo")
        container.mainContext.insert(demo)
        try container.mainContext.save()
        try await attachScreenshot(
            ContentView().modelContainer(container),
            name: "fNIIRSRecordIR-Welcome"
        )
        let largeName = ProfileNameLabel(
            name: "A very long demonstration profile name", profileID: profileID,
            suffix: " · MUSE fNIRS-EEG device"
        )
        .font(.subheadline)
        .environment(\.profileBadgeCatalog, [profileID: summary.featured])
        .dynamicTypeSize(.accessibility3)
        .padding()
        .background(AppPalette.background)
        .preferredColorScheme(.dark)
        try await attachScreenshot(largeName, name: "fNIIRSRecordIR-AccessibleName")
    }

    private func attachScreenshot<V: View>(_ view: V, name: String) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.overrideUserInterfaceStyle = .dark
        let host = UIHostingController(rootView: view)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(400))
        host.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: host.view.bounds).image { _ in
            XCTAssertTrue(host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true))
        }
        XCTAssertGreaterThan(try XCTUnwrap(image.pngData()).count, 10_000)
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
