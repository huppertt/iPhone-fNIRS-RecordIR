import XCTest
@testable import fNIIRSRecordIR

@MainActor
final class ReviewTrendTests: XCTestCase {
    func testDailyTrendsIncludeOnlySelectedSessionAndProfileInTimeOrder() async {
        let profileID = UUID()
        let session = ParticipantSession(profileID: profileID)
        let otherSession = ParticipantSession(profileID: profileID)
        let first = scan(profileID: profileID, sessionID: session.id, time: 100)
        let last = scan(profileID: profileID, sessionID: session.id, time: 200)
        let other = scan(profileID: profileID, sessionID: otherSession.id, time: 150)
        let otherProfile = scan(profileID: UUID(), sessionID: session.id, time: 175)
        let selected = HealthDashboardMode.dailyScans(
            profileID: profileID, sessionID: session.id,
            scans: [last, other, otherProfile, first], participantSessions: [session, otherSession]
        )
        XCTAssertEqual(selected.map(\.id), [first.id, last.id])
    }

    func testLegacyDailyTrendsDoNotIncludeOtherDaysOrAssignedSessions() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let profileID = UUID()
        let first = scan(profileID: profileID, time: 100)
        let sameDay = scan(profileID: profileID, time: 200)
        let nextDay = scan(profileID: profileID, time: 86_500)
        let assigned = scan(profileID: profileID, sessionID: UUID(), time: 150)
        let otherProfile = scan(profileID: UUID(), time: 175)
        let selected = HealthDashboardMode.dailyScans(
            profileID: profileID, sessionID: first.id,
            scans: [sameDay, nextDay, assigned, otherProfile, first],
            participantSessions: [], calendar: calendar
        )
        XCTAssertEqual(selected.map(\.id), [first.id, sameDay.id])
    }

    func testDailySelectionRejectsMissingSessionAndAnotherProfilesAnchor() async {
        let profileID = UUID()
        let other = scan(profileID: UUID(), time: 100)
        for id in [UUID(), other.id] {
            XCTAssertTrue(HealthDashboardMode.dailyScans(
                profileID: profileID, sessionID: id, scans: [other], participantSessions: []
            ).isEmpty)
        }
    }

    private func scan(profileID: UUID, sessionID: UUID? = nil, time: TimeInterval) -> RecordingSession {
        RecordingSession(
            profileID: profileID, participantSessionID: sessionID, device: .museFNIRSEEG,
            startedAt: Date(timeIntervalSince1970: time), durationSeconds: 30,
            qualityPassed: true, qualityWarning: ""
        )
    }
}
