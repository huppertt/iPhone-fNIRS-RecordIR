import XCTest
import PDFKit
import SwiftData
import SwiftUI
@testable import fNIIRSRecordIR

@MainActor
final class SummaryReportTests: XCTestCase {
    private let profileID = UUID()
    private let sessionID = UUID()
    private let baseDate = Date(timeIntervalSince1970: 1_798_800_000)

    private func scan(
        _ index: Int, profile: UUID? = nil, session: UUID? = nil,
        device: CaptureDevice = .museFNIRSEEG, rejectedEEG: Bool = false
    ) throws -> RecordingSession {
        let metrics = SessionSummaryMetrics(
            heartRateBPM: 65 + Double(index), hrvRMSSDMilliseconds: 30,
            bloodOxygenSaturationPercent: 97, tissueOxygenSaturationPercent: 65,
            cerebralBloodFlowAU: 1 + Double(index) / 10, hbo2Micromolar: 42, hbrMicromolar: 18,
            alphaToDeltaRatio: rejectedEEG ? nil : 2, betaToDeltaRatio: rejectedEEG ? nil : 4,
            eegArtifactFraction: rejectedEEG ? 0.9 : 0.1
        )
        return RecordingSession(
            profileID: profile ?? profileID, participantSessionID: session ?? sessionID, device: device,
            startedAt: baseDate.addingTimeInterval(Double(index) * 180),
            durationSeconds: 120, qualityPassed: !rejectedEEG,
            qualityWarning: rejectedEEG ? "Reposition EEG contacts" : "", recordingKind: .quick,
            eegFilePath: device.includesEEG ? "/synthetic/data.json" : nil,
            summaryMetricsJSON: String(decoding: try JSONEncoder().encode(metrics), as: UTF8.self)
        )
    }

    private func document(_ scope: SummaryReportScope, scans: [RecordingSession]) throws -> SummaryReportDocument {
        try SummaryReportDocument.make(
            scope: scope, profileID: profileID, profileName: "Report Demo",
            recordings: scans,
            participantSessions: [ParticipantSession(id: sessionID, profileID: profileID, startedAt: baseDate)],
            generatedAt: baseDate
        )
    }

    func testWeeklyScopeAndSessionAveragesMatchDashboardWithoutOtherProfiles() throws {
        let records = try [
            scan(0), scan(2), scan(20, session: UUID()), scan(5, profile: UUID())
        ]
        let report = try document(.weekly, scans: records)
        XCTAssertEqual(report.records.count, 3)
        XCTAssertEqual(report.overviewMetrics?.heartRateBPM, 85)
        XCTAssertTrue(report.description.contains("2 sessions"))
        XCTAssertTrue(report.description.contains("not a calendar-week filter"))
        XCTAssertFalse(report.records.contains { $0.id == records[3].id })
        let first = try document(.weekly, scans: Array(records.prefix(2)))
        XCTAssertEqual(first.overviewMetrics?.heartRateBPM, 66)
    }

    func testDailyScopeAndSelectedMiddleRecordingAreIsolated() throws {
        let records = try [scan(0), scan(1), scan(2), scan(3, session: UUID()), scan(4, profile: UUID())]
        let daily = try document(.daily(sessionID), scans: records)
        // The real route passes the saved participant-session entry.
        let entry = ParticipantSession(id: sessionID, profileID: profileID, startedAt: baseDate)
        let dailyWithEntry = try SummaryReportDocument.make(
            scope: .daily(sessionID), profileID: profileID, profileName: "Report Demo",
            recordings: records, participantSessions: [entry]
        )
        XCTAssertEqual(dailyWithEntry.records.map(\.id), Array(records.prefix(3)).map(\.id))
        XCTAssertEqual(dailyWithEntry.overviewMetrics?.heartRateBPM, 67)
        XCTAssertEqual(daily.records.count, 3)
        let recording = try document(.recording(records[1].id), scans: records)
        XCTAssertEqual(recording.records.map(\.id), [records[1].id])
        XCTAssertEqual(recording.contextRecords.count, 3)
        XCTAssertEqual(recording.overviewMetrics?.heartRateBPM, 66)
        XCTAssertTrue(recording.trends.allSatisfy {
            $0.points.filter(\.selected).map(\.recordID) == [records[1].id]
        })
    }

    func testUnknownOrForeignSelectionAndEmptyReportsFailExplicitly() throws {
        XCTAssertThrowsError(try document(.weekly, scans: []))
        XCTAssertThrowsError(try document(.daily(UUID()), scans: [scan(0)]))
        let foreign = try scan(0, profile: UUID())
        XCTAssertThrowsError(try document(.recording(foreign.id), scans: [foreign]))
    }

    func testPaginationKeepsAllPointsAndQualityReasonsWithoutInventingZeros() throws {
        let records = try (0..<15).map { try scan($0, rejectedEEG: $0 == 7) }
        let report = try document(.weekly, scans: records)
        let eegPanels = report.trends.filter { $0.brainMeasurement == .eeg }
        XCTAssertEqual(eegPanels.count, 2)
        XCTAssertEqual(eegPanels.flatMap(\.points).map(\.recordID), records.map(\.id))
        XCTAssertTrue(report.trends.allSatisfy { $0.points.count <= 10 })
        XCTAssertFalse(eegPanels[0].title.contains("continued"))
        XCTAssertTrue(eegPanels[1].title.contains("continued"))
        let missing = try XCTUnwrap(eegPanels.flatMap(\.points).first { $0.recordID == records[7].id })
        XCTAssertNil(missing.value)
        XCTAssertTrue(try XCTUnwrap(missing.unavailableMessage).contains("quality checks"))
        let recording = try document(.recording(records[7].id), scans: records)
        XCTAssertTrue(try XCTUnwrap(recording.overviewEEGMessage).contains("quality checks"))
        XCTAssertTrue(recording.records[0].notes.joined().contains("does not mean no brain activity"))
        let nirs = try document(.weekly, scans: [scan(0, device: .mendiNIRS)])
        XCTAssertFalse(nirs.trends.contains { $0.brainMeasurement == .eeg })
        XCTAssertNil(nirs.overviewEEGMessage)
    }

    func testCognitiveOnlyResultsIncludedWithoutFabricatedBrainMetrics() throws {
        let record = try scan(0, device: .cognitiveOnly)
        record.summaryMetricsJSON = nil
        record.recordingKindRawValue = RecordingKind.cognitive.rawValue
        let performance = CognitiveTaskPerformance(
            taskType: "Go-No-Go", startedAt: baseDate, completedAt: baseDate.addingTimeInterval(120),
            durationSeconds: 120, totalTrials: 20, correctTrials: 18, goTrials: 10, noGoTrials: 10,
            averageReactionTimeMilliseconds: 345, percentCorrect: 90, phases: [], trials: []
        )
        record.cognitiveTaskJSON = String(decoding: try JSONEncoder().encode(performance), as: UTF8.self)
        let report = try document(.recording(record.id), scans: [record])
        XCTAssertTrue(report.trends.isEmpty)
        XCTAssertTrue(report.overviewValues.isEmpty)
        XCTAssertFalse(report.records[0].includesEEG)
        XCTAssertFalse(report.records[0].includesFNIRS)
        XCTAssertEqual(report.tasks.count, 1)
        XCTAssertTrue(report.tasks[0].results.contains { $0.contains("90.0 %") })
        XCTAssertTrue(report.tasks[0].results.contains { $0.contains("345.0 ms") })
    }

    func testGeneratedPDFHasEveryPageReadableTextBrainsAndDisclaimerAndCleansUp() throws {
        let records = try (0..<10).map { try scan($0, rejectedEEG: $0 == 3) }
        for scope in [SummaryReportScope.weekly, .daily(sessionID), .recording(records[3].id)] {
            let report = try document(scope, scans: records)
            let url = try SummaryReportExporter.write(report)
            let pdf = try XCTUnwrap(PDFDocument(url: url))
            XCTAssertEqual(pdf.pageCount, report.pages.count)
            let text = pdf.string ?? ""
            XCTAssertTrue(text.contains("Report Demo"))
            XCTAssertTrue(text.contains("Values are not clinically validated"))
            XCTAssertTrue(text.contains("Reposition EEG contacts"))
            XCTAssertTrue(text.contains("did not pass quality checks"))
            XCTAssertTrue(text.contains(scope.title))
            for index in 0..<pdf.pageCount {
                let page = try XCTUnwrap(pdf.page(at: index))
                XCTAssertEqual(page.bounds(for: .mediaBox).size, scope.pageSize)
                XCTAssertTrue((page.string ?? "").contains("\(index + 1) / \(pdf.pageCount)"))
                XCTAssertTrue((page.string ?? "").contains("fNIIRS RecordIR"))
                let lines = page.selection(for: NSRange(location: 0, length: page.numberOfCharacters))?.selectionsByLine() ?? []
                for line in lines {
                    let bounds = line.bounds(for: page)
                    XCTAssertGreaterThanOrEqual(bounds.minY, 20, "Clipped text: \(line.string ?? "")")
                    XCTAssertLessThanOrEqual(bounds.maxY, scope.pageSize.height - 20, "Clipped text: \(line.string ?? "")")
                    XCTAssertGreaterThanOrEqual(bounds.minX, 20)
                    XCTAssertLessThanOrEqual(bounds.maxX, scope.pageSize.width - 20)
                }
            }
            if case .weekly = scope {
                let eegPage = report.pages.firstIndex { page in
                    if case .trends(let panels) = page {
                        return panels.contains { $0.brainMeasurement == .eeg }
                    }
                    return false
                }
                for index in [0, 1, try XCTUnwrap(eegPage)] {
                    let page = try XCTUnwrap(pdf.page(at: index))
                    let attachment = XCTAttachment(image: page.thumbnail(of: CGSize(width: 918, height: 1188), for: .mediaBox))
                    attachment.name = "SummaryReport-Page-\(index + 1)"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
                let attachment = XCTAttachment(contentsOfFile: url)
                attachment.name = "SummaryReport-SyntheticDemo.pdf"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            try SummaryReportExporter.remove(url)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
        }
    }

    func testLongAnalysisErrorsAreFullyPaginated() throws {
        let record = try scan(0)
        let error = String(repeating: "Analysis detail. ", count: 250)
        record.summaryError = error
        let report = try document(.recording(record.id), scans: [record])
        let chunks = report.pages.compactMap { page -> String? in
            if case .note(_, let text) = page { return text }
            return nil
        }
        XCTAssertTrue(chunks.joined().contains(error))
        XCTAssertTrue(chunks.allSatisfy { $0.count <= 1_200 })
    }

    func testMissingDataUsesDottedBridgesAndSolidAdjacentSegments() {
        let segments = SummaryReportLineSegment.connecting([nil, 1, 2, nil, nil, 5, 6, nil])
        XCTAssertEqual(segments, [
            SummaryReportLineSegment(startIndex: 1, endIndex: 2),
            SummaryReportLineSegment(startIndex: 2, endIndex: 5),
            SummaryReportLineSegment(startIndex: 5, endIndex: 6)
        ])
        XCTAssertEqual(segments.map(\.bridgesMissingData), [false, true, false])
        XCTAssertTrue(SummaryReportLineSegment.connecting([nil, nil]).isEmpty)
        XCTAssertTrue(SummaryReportLineSegment.connecting([nil, 0, nil]).isEmpty)
        XCTAssertEqual(SummaryReportLineSegment.connecting([0, .nan, .infinity, 3]).map(\.bridgesMissingData), [true])
    }

    func testWeeklyRowsGroupByLocalCalendarWeekAndKeepTenTogether() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        calendar.firstWeekday = 2
        let monday = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 2, hour: 12)))
        let records = try (0..<13).map { index in
            let record = try scan(index)
            let day = index < 11 ? 0 : 7
            record.startedAt = try XCTUnwrap(calendar.date(byAdding: .day, value: day, to: monday))
                .addingTimeInterval(Double(index) * 60)
            return record
        }
        let report = try SummaryReportDocument.make(
            scope: .weekly, profileID: profileID, profileName: "Report Demo",
            recordings: records.reversed(), participantSessions: [], calendar: calendar
        )
        let rows = report.trends.filter { $0.brainMeasurement == .flow }
        XCTAssertEqual(rows.map { $0.points.count }, [10, 1, 2])
        XCTAssertEqual(rows.flatMap(\.points).map(\.recordID), records.map(\.id))
        XCTAssertTrue(rows.allSatisfy { $0.rangeLabel.contains("Week of") })
        XCTAssertTrue(rows[1].rangeLabel.contains("continued"))
        XCTAssertTrue(rows[2].title.contains("continued"))
        XCTAssertFalse(rows[0].rangeLabel.contains("continued"))
        for row in rows {
            XCTAssertEqual(Set(row.points.map { calendar.component(.weekOfYear, from: $0.date) }).count, 1)
        }
        let ten = try document(.weekly, scans: Array(records.prefix(10)))
        XCTAssertEqual(ten.trends.filter { $0.brainMeasurement == .flow }.count, 1)
        XCTAssertEqual(SummaryReportScope.weekly.pageSize, CGSize(width: 792, height: 612))
        XCTAssertEqual(SummaryReportScope.daily(sessionID).pageSize, CGSize(width: 612, height: 792))
    }

    func testRenderVibrantBrainAppIcon() throws {
        let renderer = ImageRenderer(content:
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.02, green: 0.07, blue: 0.16), .black],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
                FrontalBrainImage(leftLevel: 0.85, rightLevel: 0.65)
                    .frame(width: 900, height: 900)
            }
            .frame(width: 1024, height: 1024)
        )
        renderer.scale = 1
        let image = try XCTUnwrap(renderer.uiImage)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let opaque = UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            UIColor.black.setFill()
            UIRectFill(CGRect(origin: .zero, size: image.size))
            image.draw(at: .zero)
        }
        let cgImage = try XCTUnwrap(opaque.cgImage)
        XCTAssertEqual(cgImage.width, 1024)
        XCTAssertEqual(cgImage.height, 1024)
        XCTAssertTrue([CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(cgImage.alphaInfo))
        let attachment = XCTAttachment(image: opaque)
        attachment.name = "fNIIRSRecordIR-NewAppIcon"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testBrainImagesAreOpaqueHighResolutionAndRetainIntensityDifferences() throws {
        let low = try SummaryReportExporter.brainImage(level: 0.1)
        let high = try SummaryReportExporter.brainImage(level: 0.9)
        let cgImage = try XCTUnwrap(high.cgImage)
        XCTAssertEqual(cgImage.width, 540)
        XCTAssertEqual(cgImage.height, 540)
        XCTAssertTrue([CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(cgImage.alphaInfo),
                      "Flattened brain must not have an alpha channel: \(cgImage.alphaInfo.rawValue)")
        XCTAssertNotEqual(low.pngData(), high.pngData())
        let attachment = XCTAttachment(image: high)
        attachment.name = "Report-Opaque-Brain"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testReportButtonsAndNativeShareSheetRenderOnIPhone() async throws {
        let container = try ModelContainer(
            for: ParticipantProfile.self, ParticipantSession.self, RecordingSession.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let profile = ParticipantProfile(name: "Report Demo")
        let record = try scan(0)
        profile.id = profileID
        container.mainContext.insert(profile)
        container.mainContext.insert(ParticipantSession(id: sessionID, profileID: profileID, startedAt: baseDate))
        container.mainContext.insert(record)
        try container.mainContext.save()
        let weekly = NavigationStack {
            FullReviewDashboardScreen(
                profileID: profileID, openProfile: { _ in }, collectData: { _ in }, openRecording: { _, _ in },
                returnWelcome: {}
            )
        }.modelContainer(container).preferredColorScheme(.dark)
        try await capture(weekly, name: "Report-Weekly-Button")
        let daily = NavigationStack {
            FullReviewDashboardScreen(
                profileID: profileID, sessionID: sessionID,
                openProfile: { _ in }, collectData: { _ in }, openRecording: { _, _ in }, returnWelcome: {}
            )
        }.modelContainer(container).preferredColorScheme(.dark)
        try await capture(daily, name: "Report-Daily-Button")
        let recording = NavigationStack {
            SessionSummaryScreen(
                profile: profile, sessionID: record.id, openLiveBrainView: { _, _, _ in }, openTrendReview: { _ in },
                openProfile: {}, runAnotherQuickScan: { _ in }, runAnotherScan: { _ in },
                returnHome: {}
            )
        }.modelContainer(container).preferredColorScheme(.dark)
        try await capture(recording, name: "Report-Recording-Button")
        let report = try document(.recording(record.id), scans: [record])
        let url = try SummaryReportExporter.write(report)
        let share = Color.black.sheet(isPresented: .constant(true)) {
            SummaryReportShareSheet(url: url, completed: { _ in })
        }
        try await capture(share, name: "Report-Native-Share", expectShareSheet: true)
        try SummaryReportExporter.remove(url)
    }

    private func capture<V: View>(_ view: V, name: String, expectShareSheet: Bool = false) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.overrideUserInterfaceStyle = .dark
        let host = UIHostingController(rootView: view)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(expectShareSheet ? 2_000 : 350))
        host.view.layoutIfNeeded()
        if expectShareSheet {
            XCTAssertNotNil(host.presentedViewController)
            func containsActivity(_ controller: UIViewController) -> Bool {
                if controller is UIActivityViewController { return true }
                if let presented = controller.presentedViewController, containsActivity(presented) { return true }
                return controller.children.contains(where: containsActivity)
            }
            XCTAssertTrue(containsActivity(host), "Native PDF activity controller must actually be presented.")
        }
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if expectShareSheet {
            host.dismiss(animated: false)
        }
    }
}
