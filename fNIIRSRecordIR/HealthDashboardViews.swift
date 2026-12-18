import SwiftData
import SwiftUI

enum HealthDashboardMode {
    case trend(profileID: UUID, sessionID: UUID)
    case fullReview

    static func dailyScans(
        profileID: UUID, sessionID: UUID,
        scans: [RecordingSession], participantSessions: [ParticipantSession],
        calendar: Calendar = .current
    ) -> [RecordingSession] {
        let selected = if let session = participantSessions.first(where: {
            $0.id == sessionID && $0.profileID == profileID
        }) {
            scans.filter { $0.profileID == profileID && $0.participantSessionID == session.id }
        } else if let anchor = scans.first(where: { $0.id == sessionID && $0.profileID == profileID }) {
            scans.filter {
                $0.profileID == profileID &&
                    ((anchor.participantSessionID != nil && $0.participantSessionID == anchor.participantSessionID) ||
                     (anchor.participantSessionID == nil && $0.participantSessionID == nil &&
                      calendar.isDate($0.startedAt, inSameDayAs: anchor.startedAt)))
            }
        } else {
            [RecordingSession]()
        }
        return selected.sorted { $0.startedAt < $1.startedAt }
    }
}

extension SummaryReportDocument {
    @MainActor
    static func make(
        scope: SummaryReportScope,
        profileID: UUID,
        profileName: String,
        recordings: [RecordingSession],
        participantSessions: [ParticipantSession],
        generatedAt: Date = .now,
        calendar: Calendar = .current
    ) throws -> SummaryReportDocument {
        let profileScans = recordings.filter { $0.profileID == profileID }.sorted { $0.startedAt < $1.startedAt }
        let selected: [RecordingSession]
        let context: [RecordingSession]
        let overview: DashboardSession
        let scopeDescription: String
        switch scope {
        case .weekly:
            selected = profileScans
            context = selected
            let sessions = DashboardSession.aggregate(selected)
            guard let latest = sessions.last else { throw SummaryReportError.noRecordings }
            overview = latest
            scopeDescription = "\(sessions.count) sessions • \(selected.count) recordings. Weekly means across all saved sessions, not a calendar-week filter. Summary values are the latest session averages; detailed plots show individual recordings."
        case .daily(let sessionID):
            selected = HealthDashboardMode.dailyScans(
                profileID: profileID, sessionID: sessionID, scans: profileScans, participantSessions: participantSessions
            )
            context = selected
            guard let latest = selected.last else { throw SummaryReportError.noRecordings }
            overview = DashboardSession(scan: latest)
            scopeDescription = "\(selected.count) recordings in the selected day's session. Summary values are the latest recording; plots include all recordings in this session."
        case .recording(let recordingID):
            guard let record = profileScans.first(where: { $0.id == recordingID }) else {
                throw SummaryReportError.noRecordings
            }
            selected = [record]
            context = HealthDashboardMode.dailyScans(
                profileID: profileID, sessionID: recordingID, scans: profileScans, participantSessions: participantSessions
            )
            overview = DashboardSession(scan: record)
            scopeDescription = "Selected recording: \(record.startedAt.formatted(date: .abbreviated, time: .shortened)). Summary and cognitive results describe this recording only. Brain comparison panels include \(context.count) recordings from its day's session and mark the selected recording."
        }
        func snapshot(_ scan: RecordingSession) -> SummaryReportRecord {
            var notes: [String] = []
            if !scan.qualityPassed { notes.append("Signal quality warning: \(scan.qualityWarning)") }
            if let error = scan.summaryError { notes.append("Summary analysis: \(error)") }
            if scan.device.includesEEG, let reason = scan.eegUnavailableMessage {
                notes.append("EEG: \(reason) This does not mean no brain activity.")
            }
            if let error = scan.taskGLMAnalysisError { notes.append("Task activity analysis: \(error)") }
            return SummaryReportRecord(
                id: scan.id, date: scan.startedAt, device: scan.device.title,
                duration: ProfileRecordingSummary.formattedDuration(scan.durationSeconds),
                metrics: scan.summaryMetrics, includesFNIRS: scan.device.includesFNIRS, includesEEG: scan.device.includesEEG,
                eegUnavailableMessage: scan.eegUnavailableMessage, notes: notes
            )
        }
        let metrics = overview.summaryMetrics
        let metricDefinitions = [DashboardCategory.vascular, .neural, .cardiovascular].flatMap(\.metrics).filter { metric in
            [.alpha, .beta, .alphaBeta].contains(metric) ? selected.contains { $0.device.includesEEG }
                : selected.contains { $0.device.includesFNIRS }
        }
        var values = metricDefinitions.map { metric in
            SummaryReportValue(
                id: metric.rawValue, title: metric.title, value: metric.value(in: metrics),
                formatted: metric.formatted(metric.value(in: metrics)), color: metric.color
            )
        }
        if let fraction = metrics?.eegArtifactFraction {
            values.append(SummaryReportValue(
                id: "artifacts", title: "EEG artifact rejected", value: fraction * 100,
                formatted: BrainValueFormatting.string(fraction * 100, suffix: "%"), color: .teal
            ))
        }
        let isRecording: Bool
        if case .recording = scope { isRecording = true } else { isRecording = false }
        var trends: [SummaryReportTrend] = []
        for metric in metricDefinitions {
            let isEEG = [.alpha, .beta, .alphaBeta].contains(metric)
            // A recording PDF includes only the three brain-comparison measurements.
            if isRecording && ![.bloodFlow, .tissueOxygen, .alphaBeta].contains(metric) { continue }
            let applicable = context.filter { isEEG ? $0.device.includesEEG : $0.device.includesFNIRS }
            let groups: [[RecordingSession]]
            if case .weekly = scope {
                groups = Dictionary(grouping: applicable) {
                    calendar.dateInterval(of: .weekOfYear, for: $0.startedAt)?.start
                        ?? calendar.startOfDay(for: $0.startedAt)
                }.sorted { $0.key < $1.key }.map { $0.value }
            } else {
                groups = [applicable]
            }
            var rowNumber = 0
            for group in groups {
                for start in stride(from: 0, to: group.count, by: 10) {
                    let chunk = Array(group[start..<min(start + 10, group.count)])
                    let weekLabel: String
                    if case .weekly = scope, let first = chunk.first {
                        let weekStart = calendar.dateInterval(of: .weekOfYear, for: first.startedAt)?.start
                            ?? calendar.startOfDay(for: first.startedAt)
                        weekLabel = "Week of \(weekStart.formatted(date: .abbreviated, time: .omitted)) • "
                    } else {
                        weekLabel = ""
                    }
                    let brainMeasurement: BrainSummaryMeasurement? = switch metric {
                    case .bloodFlow: .flow
                    case .tissueOxygen: .tissueOxygen
                    case .alphaBeta: .eeg
                    default: nil
                    }
                    trends.append(SummaryReportTrend(
                        title: metric.title + (rowNumber > 0 ? " (continued)" : ""), color: metric.color,
                        points: chunk.map { scan in
                            let raw = metric.value(in: scan.summaryMetrics)
                            let value = raw.flatMap { $0.isFinite ? $0 : nil }
                            return SummaryReportPoint(
                                recordID: scan.id, date: scan.startedAt, value: value, formatted: metric.formatted(value),
                                unavailableMessage: isEEG && value == nil ? scan.eegUnavailableMessage : nil,
                                selected: isRecording && selected.first?.id == scan.id
                            )
                        },
                        brainMeasurement: brainMeasurement,
                        rangeLabel: "\(weekLabel)Recordings \(start + 1)–\(start + chunk.count) of \(group.count)\(rowNumber > 0 ? " • continued from previous row" : ""). Cognitive-test brain values represent task-rest periods."
                    ))
                    rowNumber += 1
                }
            }
        }
        let tasks = selected.flatMap { DashboardSession(scan: $0).cognitiveTaskRuns }
            .sorted { $0.startedAt < $1.startedAt }.map { run in
                SummaryReportTask(
                    title: run.kind.title, date: run.startedAt, level: run.level,
                    results: [
                        "\(run.kind.scoreTitle): \(BrainValueFormatting.string(run.scorePercent, suffix: "%"))",
                        "\(run.kind.timeTitle): \(BrainValueFormatting.string(run.timeMilliseconds, suffix: "ms"))"
                    ] + run.results.map { "\($0.title): \($0.value)" }
                )
            }
        let message = overview.includesEEG && metrics?.alphaBetaRatio == nil
            ? overview.eegUnavailableMessage ?? "No valid EEG ratio is available for this summary." : nil
        return SummaryReportDocument(
            scope: scope, profileID: profileID, profileName: profileName, generatedAt: generatedAt,
            description: scopeDescription, records: selected.map(snapshot), overviewMetrics: metrics,
            overviewValues: values, overviewEEGMessage: message, trends: trends, tasks: tasks,
            contextRecords: context.map(snapshot)
        )
    }
}

private enum DashboardMetric: String, CaseIterable, Identifiable {
    case alpha
    case beta
    case alphaBeta
    case tissueOxygen
    case hbo2
    case hbr
    case bloodFlow
    case heartRate
    case hrv
    case bloodOxygen

    var id: String { rawValue }

    var title: String {
        switch self {
        case .alpha: "Alpha / delta power"
        case .beta: "Beta / delta power"
        case .alphaBeta: "EEG Alpha / Beta Ratio"
        case .tissueOxygen: "Tissue oxygen saturation"
        case .hbo2: "HbO₂"
        case .hbr: "HbR"
        case .bloodFlow: "Cerebral blood flow"
        case .heartRate: "Heart rate"
        case .hrv: "Heart-rate variability"
        case .bloodOxygen: "Blood oxygen saturation"
        }
    }

    var suffix: String {
        switch self {
        case .tissueOxygen, .bloodOxygen: "%"
        case .hbo2, .hbr: "µM"
        case .bloodFlow: "a.u."
        case .heartRate: "bpm"
        case .hrv: "ms"
        case .alpha, .beta, .alphaBeta: "ratio"
        }
    }

    var color: Color {
        switch self {
        case .alpha: .purple
        case .beta: .yellow
        case .alphaBeta: .teal
        case .tissueOxygen, .hbr: .blue
        case .hbo2, .bloodOxygen: .red
        case .bloodFlow: AppPalette.green
        case .heartRate, .hrv: AppPalette.cyan
        }
    }

    var higherIsBetter: Bool? {
        switch self {
        case .alpha, .beta, .tissueOxygen, .hbo2, .bloodOxygen, .bloodFlow: true
        case .heartRate, .hrv: false
        case .hbr, .alphaBeta: nil
        }
    }

    func value(in metrics: SessionSummaryMetrics?) -> Double? {
        guard let metrics else { return nil }
        return switch self {
        case .alpha: metrics.alphaToDeltaRatio
        case .beta: metrics.betaToDeltaRatio
        case .alphaBeta: metrics.alphaBetaRatio
        case .tissueOxygen: metrics.tissueOxygenSaturationPercent
        case .hbo2: metrics.hbo2Micromolar
        case .hbr: metrics.hbrMicromolar
        case .bloodFlow: metrics.cerebralBloodFlowAU
        case .heartRate: metrics.heartRateBPM
        case .hrv: metrics.hrvRMSSDMilliseconds
        case .bloodOxygen: metrics.bloodOxygenSaturationPercent
        }
    }

    func formatted(_ value: Double?) -> String {
        BrainValueFormatting.string(value, suffix: suffix, decimals: suffix == "ratio" ? 2 : 1)
    }

    func activityLevel(for value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return switch self {
        case .tissueOxygen, .bloodOxygen:
            min(1, max(0, value / 100))
        case .heartRate:
            min(1, max(0, value / 180))
        case .hbo2, .hbr:
            0.5 + 0.5 * value / (abs(value) + 60)
        default:
            abs(value) / (abs(value) + (self == .hrv ? 100.0 : 1.0))
        }
    }
}

private enum DashboardCategory: String, CaseIterable, Identifiable {
    case neural
    case vascular
    case cardiovascular
    case cognitive

    var id: String { rawValue }

    var title: String {
        switch self {
        case .neural: "Neural Activity"
        case .vascular: "Brain Vascular Health"
        case .cardiovascular: "Cardiovascular Health"
        case .cognitive: "Cognitive Performance"
        }
    }

    var subtitle: String {
        switch self {
        case .neural: "EEG activity and power ratios"
        case .vascular: "Brain oxygenation and blood flow"
        case .cardiovascular: "Heart and blood oxygen measures"
        case .cognitive: "Task-based performance"
        }
    }

    var symbol: String {
        switch self {
        case .neural: "waveform.path.ecg"
        case .vascular: "brain.head.profile"
        case .cardiovascular: "heart"
        case .cognitive: "puzzlepiece.extension"
        }
    }

    var color: Color {
        switch self {
        case .neural: .purple
        case .vascular: AppPalette.green
        case .cardiovascular: AppPalette.cyan
        case .cognitive: .orange
        }
    }

    var metrics: [DashboardMetric] {
        switch self {
        case .neural: [.alphaBeta, .alpha, .beta]
        case .vascular: [.tissueOxygen, .hbo2, .hbr, .bloodFlow]
        case .cardiovascular: [.heartRate, .hrv, .bloodOxygen]
        case .cognitive: []
        }
    }
}

@MainActor
private struct DashboardTaskActivity {
    let analysis: TaskGLMAnalysis?
    let errorMessage: String?
    let summaryError: String?
    let hasSummaryMetrics: Bool
    let device: CaptureDevice

    init(scan: RecordingSession) {
        analysis = scan.taskGLMAnalysis
        errorMessage = scan.taskGLMAnalysisError
        summaryError = scan.summaryError
        hasSummaryMetrics = scan.summaryMetrics != nil
        device = scan.device
    }
}

private enum DashboardCognitiveTaskKind: String, CaseIterable, Identifiable {
    case goNoGo
    case nBack
    case memory
    case trails

    var id: String { rawValue }

    var title: String {
        switch self {
        case .goNoGo: "Go-No-Go"
        case .nBack: "N-back"
        case .memory: "Memory"
        case .trails: "Trails"
        }
    }

    var symbol: String {
        switch self {
        case .goNoGo: "hand.tap"
        case .nBack: "textformat.abc"
        case .memory: "square.grid.2x2"
        case .trails: "point.topleft.down.to.point.bottomright.curvepath"
        }
    }

    var scoreTitle: String {
        self == .trails ? "Completion rate" : "Accuracy"
    }

    var timeTitle: String {
        self == .trails ? "Puzzle completion time" : "Correct-response reaction time"
    }
}

private struct DashboardCognitiveResult: Identifiable {
    let title: String
    let value: String

    var id: String { title }
}

private struct DashboardCognitiveTaskRun: Identifiable {
    let kind: DashboardCognitiveTaskKind
    let startedAt: Date
    let level: String
    let scorePercent: Double
    let timeMilliseconds: Double?
    let results: [DashboardCognitiveResult]
    let activity: DashboardTaskActivity?

    var id: String { "\(kind.rawValue)-\(startedAt.timeIntervalSince1970)" }
}

private struct DashboardMetricObservation: Identifiable {
    let id: UUID
    let profileID: UUID
    let startedAt: Date
    let metrics: SessionSummaryMetrics
    let isTaskRest: Bool
}

@MainActor
private struct DashboardSession: Identifiable {
    let id: UUID
    let profileID: UUID
    let participantSessionID: UUID?
    let startedAt: Date
    let summaryMetrics: SessionSummaryMetrics?
    let summaryObservations: [DashboardMetricObservation]
    let cognitiveTasks: [CognitiveTaskPerformance]
    let nBackTasks: [NBackTaskPerformance]
    let memoryTasks: [MemoryTaskPerformance]
    let trailMakingTasks: [TrailMakingTaskPerformance]
    let taskActivities: [Date: DashboardTaskActivity]
    let containsTaskRestMetrics: Bool
    let eegUnavailableMessage: String?
    let includesEEG: Bool

    static func aggregate(_ scans: [RecordingSession]) -> [DashboardSession] {
        let groups = Dictionary(grouping: scans) { scan in
            scan.participantSessionID.map { "session:\($0.uuidString)" }
                ?? "day:\(Calendar.current.startOfDay(for: scan.startedAt).timeIntervalSince1970)"
        }
        return groups.values
            .map { DashboardSession(scans: $0, sessionID: $0.first?.participantSessionID) }
            .sorted { $0.startedAt < $1.startedAt }
    }

    var cognitiveTaskRuns: [DashboardCognitiveTaskRun] {
        let goNoGoRuns = cognitiveTasks.map { task in
            DashboardCognitiveTaskRun(
                kind: .goNoGo,
                startedAt: task.startedAt,
                level: task.difficulty?.title ?? "Easy",
                scorePercent: task.percentCorrect,
                timeMilliseconds: task.averageReactionTimeMilliseconds,
                results: [
                    DashboardCognitiveResult(title: "Correct responses", value: "\(task.correctTrials) / \(task.totalTrials)"),
                    DashboardCognitiveResult(title: "Go / No-Go trials", value: "\(task.goTrials) / \(task.noGoTrials)")
                ],
                activity: taskActivities[task.startedAt]
            )
        }
        let nBackRuns = nBackTasks.map { task in
            DashboardCognitiveTaskRun(
                kind: .nBack,
                startedAt: task.startedAt,
                level: task.level.title,
                scorePercent: task.percentCorrect,
                timeMilliseconds: task.averageReactionTimeMilliseconds,
                results: [
                    DashboardCognitiveResult(title: "Correct responses", value: "\(task.correctTrials) / \(task.totalTrials)"),
                    DashboardCognitiveResult(title: "Target trials", value: "\(task.targetTrials)")
                ],
                activity: taskActivities[task.startedAt]
            )
        }
        let memoryRuns = memoryTasks.map { task in
            DashboardCognitiveTaskRun(
                kind: .memory,
                startedAt: task.startedAt,
                level: task.level.title,
                scorePercent: task.percentCorrect,
                timeMilliseconds: task.averageReactionTimeMilliseconds,
                results: [
                    DashboardCognitiveResult(title: "Correct responses", value: "\(task.correctTrials) / \(task.totalTrials)"),
                    DashboardCognitiveResult(title: "Target objects", value: "\(task.targetTrials)"),
                    DashboardCognitiveResult(title: "Study sets", value: "\(task.blocks.count)")
                ],
                activity: taskActivities[task.startedAt]
            )
        }
        let trailsRuns = trailMakingTasks.map { task in
            DashboardCognitiveTaskRun(
                kind: .trails,
                startedAt: task.startedAt,
                level: task.level.title,
                scorePercent: task.percentComplete,
                timeMilliseconds: task.averageCompletionTimeMilliseconds,
                results: [
                    DashboardCognitiveResult(title: "Puzzles completed", value: "\(task.completedPuzzles) / \(task.totalPuzzles)"),
                    DashboardCognitiveResult(title: "Incorrect selections", value: "\(task.incorrectResponses)")
                ],
                activity: taskActivities[task.startedAt]
            )
        }
        return (goNoGoRuns + nBackRuns + memoryRuns + trailsRuns).sorted { $0.startedAt < $1.startedAt }
    }

    init(scan: RecordingSession) {
        includesEEG = scan.device.includesEEG
        eegUnavailableMessage = scan.eegUnavailableMessage
        id = scan.id
        profileID = scan.profileID
        participantSessionID = scan.participantSessionID
        startedAt = scan.startedAt
        summaryMetrics = scan.summaryMetrics
        summaryObservations = Self.summaryObservations(for: [scan])
        cognitiveTasks = scan.cognitiveTask.map { [$0] } ?? []
        nBackTasks = scan.nBackTask.map { [$0] } ?? []
        memoryTasks = scan.memoryTask.map { [$0] } ?? []
        trailMakingTasks = scan.trailMakingTask.map { [$0] } ?? []
        taskActivities = Self.taskActivities(for: [scan])
        containsTaskRestMetrics = scan.summaryMetrics != nil
            && (scan.cognitiveTask != nil || scan.nBackTask != nil || scan.memoryTask != nil || scan.trailMakingTask != nil)
    }

    init(scans: [RecordingSession], sessionID: UUID?) {
        includesEEG = scans.contains { $0.device.includesEEG }
        eegUnavailableMessage = nil
        let ordered = scans.sorted { $0.startedAt < $1.startedAt }
        let metricRows = ordered.compactMap(\.summaryMetrics)
        id = sessionID ?? ordered.first?.id ?? UUID()
        profileID = ordered.first?.profileID ?? UUID()
        participantSessionID = sessionID
        startedAt = ordered.first?.startedAt ?? .now
        summaryMetrics = Self.average(metricRows)
        summaryObservations = Self.summaryObservations(for: ordered)
        cognitiveTasks = ordered.compactMap(\.cognitiveTask)
        nBackTasks = ordered.compactMap(\.nBackTask)
        memoryTasks = ordered.compactMap(\.memoryTask)
        trailMakingTasks = ordered.compactMap(\.trailMakingTask)
        taskActivities = Self.taskActivities(for: ordered)
        containsTaskRestMetrics = ordered.contains { scan in
            scan.summaryMetrics != nil
                && (scan.cognitiveTask != nil || scan.nBackTask != nil || scan.memoryTask != nil || scan.trailMakingTask != nil)
        }
    }

    private static func taskActivities(for scans: [RecordingSession]) -> [Date: DashboardTaskActivity] {
        var result: [Date: DashboardTaskActivity] = [:]
        for scan in scans {
            let taskDates = [
                scan.cognitiveTask?.startedAt,
                scan.nBackTask?.startedAt,
                scan.memoryTask?.startedAt,
                scan.trailMakingTask?.startedAt,
            ].compactMap { $0 }
            for date in taskDates {
                result[date] = DashboardTaskActivity(scan: scan)
            }
        }
        return result
    }

    private static func summaryObservations(for scans: [RecordingSession]) -> [DashboardMetricObservation] {
        scans.compactMap { scan in
            guard let metrics = scan.summaryMetrics else { return nil }
            let isTaskRest = scan.cognitiveTask != nil
                || scan.nBackTask != nil
                || scan.memoryTask != nil
                || scan.trailMakingTask != nil
            return DashboardMetricObservation(
                id: scan.id,
                profileID: scan.profileID,
                startedAt: scan.startedAt,
                metrics: metrics,
                isTaskRest: isTaskRest
            )
        }
    }

    private static func average(_ rows: [SessionSummaryMetrics]) -> SessionSummaryMetrics? {
        guard !rows.isEmpty else { return nil }
        func mean(_ values: [Double?]) -> Double? {
            let valid = values.compactMap { value -> Double? in
                guard let value, value.isFinite else { return nil }
                return value
            }
            guard !valid.isEmpty else { return nil }
            return valid.reduce(0, +) / Double(valid.count)
        }
        return SessionSummaryMetrics(
            heartRateBPM: mean(rows.map(\.heartRateBPM)),
            hrvRMSSDMilliseconds: mean(rows.map(\.hrvRMSSDMilliseconds)),
            bloodOxygenSaturationPercent: mean(rows.map(\.bloodOxygenSaturationPercent)),
            tissueOxygenSaturationPercent: mean(rows.map(\.tissueOxygenSaturationPercent)),
            cerebralBloodFlowAU: mean(rows.map(\.cerebralBloodFlowAU)),
            hbo2Micromolar: mean(rows.map(\.hbo2Micromolar)),
            hbrMicromolar: mean(rows.map(\.hbrMicromolar)),
            alphaToDeltaRatio: mean(rows.map(\.alphaToDeltaRatio)),
            betaToDeltaRatio: mean(rows.map(\.betaToDeltaRatio)),
            eegArtifactFraction: mean(rows.map(\.eegArtifactFraction))
        )
    }
}

struct FullReviewDashboardScreen: View {
    @Query(sort: \RecordingSession.startedAt) private var sessions: [RecordingSession]
    @Query(sort: \ParticipantProfile.name) private var profiles: [ParticipantProfile]
    @Query(sort: \ParticipantSession.startedAt) private var participantSessionsForReport: [ParticipantSession]

    @State private var selectedProfileID: UUID?
    @State private var selectedSessionID: UUID?
    @State private var showingDaySelection = false
    @State private var showingProfileSelection = false
    @State private var dashboardResetID = UUID()
    let openProfile: (UUID) -> Void
    let collectData: (UUID?) -> Void
    let openRecording: (UUID, UUID) -> Void
    let returnWelcome: () -> Void
    let onProfileChange: (UUID) -> Void

    init(
        profileID: UUID? = nil, sessionID: UUID? = nil,
        openProfile: @escaping (UUID) -> Void,
        collectData: @escaping (UUID?) -> Void,
        openRecording: @escaping (UUID, UUID) -> Void,
        returnWelcome: @escaping () -> Void,
        onProfileChange: @escaping (UUID) -> Void = { _ in }
    ) {
        _selectedProfileID = State(initialValue: profileID)
        _selectedSessionID = State(initialValue: sessionID)
        self.openProfile = openProfile
        self.collectData = collectData
        self.openRecording = openRecording
        self.returnWelcome = returnWelcome
        self.onProfileChange = onProfileChange
    }

    private var navigationActions: ReviewNavigationActions {
        ReviewNavigationActions(
            home: returnWelcome,
            trends: showWeeklyTrends,
            collect: { collectData(selectedProfile?.id) },
            profile: selectedProfile.map { profile in { openProfile(profile.id) } }
        )
    }

    private var selectedProfile: ParticipantProfile? {
        guard let selectedProfileID else { return nil }
        return profiles.first { $0.id == selectedProfileID }
    }

    var body: some View {
        Group {
            if let selectedProfile {
                HealthDashboardScreen(
                    mode: selectedSessionID.map { .trend(profileID: selectedProfile.id, sessionID: $0) } ?? .fullReview,
                    profileName: selectedProfile.name,
                    profileID: selectedProfile.id,
                    sessions: sessions.filter { $0.profileID == selectedProfile.id },
                    onSessionDeleted: showWeeklyTrends,
                    reviewNavigation: navigationActions,
                    openRecording: { openRecording(selectedProfile.id, $0) }
                )
                .id(dashboardResetID)
            } else if profiles.isEmpty {
                ZStack {
                    AppPalette.background.ignoresSafeArea()
                    ContentUnavailableView(
                        "No profiles yet",
                        systemImage: "person.crop.circle",
                        description: Text("Create a profile before reviewing data.")
                    )
                }
            } else {
                ZStack {
                    AppPalette.background.ignoresSafeArea()
                    VStack(alignment: .leading, spacing: 22) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Full Review")
                                .font(.largeTitle.bold())
                            Text("Choose a profile to view its recorded data.")
                                .font(.body)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: 620, maxHeight: .infinity, alignment: .topLeading)
                }
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 12) {
                AppHeader()
                if !profiles.isEmpty { profilePicker }
                HStack(spacing: 10) {
                    trendToggle("View Weekly Trends", selected: selectedSessionID == nil) {
                        showWeeklyTrends()
                    }
                    trendToggle("View Daily Trends", selected: selectedSessionID != nil) {
                        showingDaySelection = true
                    }
                }
                .disabled(selectedProfile == nil)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(AppPalette.background)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if let selectedProfile {
                    SendSummaryReportButton(enabled: sessions.contains { $0.profileID == selectedProfile.id }) {
                        try SummaryReportDocument.make(
                            scope: selectedSessionID.map(SummaryReportScope.daily) ?? .weekly,
                            profileID: selectedProfile.id, profileName: selectedProfile.name,
                            recordings: sessions, participantSessions: participantSessionsForReport,
                        )
                    }
                }
                ReviewBottomNavigation(actions: navigationActions)
            }
        }
        .onChange(of: selectedProfileID) { _, profileID in
            if let profileID { onProfileChange(profileID) }
            showWeeklyTrends()
        }
        .sheet(isPresented: $showingProfileSelection) {
            NavigationStack {
                List(profiles) { profile in
                    Button {
                        selectedProfileID = profile.id
                        showingProfileSelection = false
                    } label: {
                        HStack {
                            ProfileNameLabel(name: profile.name, profileID: profile.id)
                            Spacer()
                            if profile.id == selectedProfileID {
                                Image(systemName: "checkmark").foregroundStyle(AppPalette.cyan)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
                .navigationTitle("Select a profile")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { showingProfileSelection = false }
                    }
                }
            }
        }
        .sheet(isPresented: $showingDaySelection) {
            if let selectedProfile {
                VStack(spacing: 0) {
                    AppHeader().padding().background(AppPalette.background)
                    NavigationStack {
                        SessionReviewSelectionScreen(profileID: selectedProfile.id) { sessionID in
                            selectedSessionID = sessionID
                            dashboardResetID = UUID()
                            showingDaySelection = false
                        }
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Cancel") { showingDaySelection = false }
                            }
                        }
                    }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    ReviewBottomNavigation(actions: ReviewNavigationActions(
                        home: { showingDaySelection = false; navigationActions.home() },
                        trends: { showingDaySelection = false; navigationActions.trends() },
                        collect: { showingDaySelection = false; navigationActions.collect() },
                        profile: navigationActions.profile.map { action in
                            { showingDaySelection = false; action() }
                        }
                    ))
                }
            }
        }
    }

    private func showWeeklyTrends() {
        selectedSessionID = nil
        dashboardResetID = UUID()
    }

    private func trendToggle(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.subheadline.weight(.semibold))
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 48)
                .foregroundStyle(selected ? .black : AppPalette.cyan)
                .background(selected ? AppPalette.cyan : AppPalette.card, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(AppPalette.cyan, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var profilePicker: some View {
        Button {
            showingProfileSelection = true
        } label: {
            HStack {
                if let selectedProfile {
                    ProfileNameLabel(name: selectedProfile.name, profileID: selectedProfile.id)
                } else {
                    Text("Select a profile")
                }
                Spacer()
                Image(systemName: "chevron.down")
            }
        }
        .buttonStyle(.plain)
        .tint(AppPalette.cyan)
        .font(.title3.weight(.semibold))
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .stroke(AppPalette.cyan.opacity(0.65), lineWidth: 2)
        }
        .accessibilityLabel("Select user profile for full review")
    }
}

struct HealthDashboardScreen: View {
    let mode: HealthDashboardMode
    let profileName: String
    var profileID: UUID? = nil
    var sessions: [RecordingSession] = []
    var onSessionDeleted: (() -> Void)? = nil
    var reviewNavigation: ReviewNavigationActions? = nil
    var openRecording: ((UUID) -> Void)? = nil

    @Query(sort: \RecordingSession.startedAt) private var allSessions: [RecordingSession]
    @Query(sort: \ParticipantSession.startedAt) private var participantSessions: [ParticipantSession]
    @Environment(\.modelContext) private var modelContext
    @State private var selectedCategory: DashboardCategory?
    @State private var showingDeleteConfirmation = false
    @State private var showingDeleteError = false
    @State private var deleteErrorMessage = ""

    init(
        mode: HealthDashboardMode,
        profileName: String,
        profileID: UUID? = nil,
        sessions: [RecordingSession] = [],
        onSessionDeleted: (() -> Void)? = nil,
        reviewNavigation: ReviewNavigationActions? = nil,
        openRecording: ((UUID) -> Void)? = nil
    ) {
        self.mode = mode
        self.profileName = profileName
        self.profileID = profileID
        self.sessions = sessions
        self.onSessionDeleted = onSessionDeleted
        self.reviewNavigation = reviewNavigation
        self.openRecording = openRecording
    }

    private var scopedSessions: [DashboardSession] {
        return switch mode {
        case .fullReview:
            DashboardSession.aggregate(sessions)
        case .trend(let profileID, let sessionID):
            HealthDashboardMode.dailyScans(
                profileID: profileID, sessionID: sessionID,
                scans: allSessions, participantSessions: participantSessions
            ).map(DashboardSession.init(scan:))
        }
    }

    private var title: String {
        return switch mode {
        case .trend: "Daily Trends"
        case .fullReview: "Weekly Trends"
        }
    }

    private var displayedCategories: [DashboardCategory] {
        DashboardCategory.allCases.filter {
            $0 != .neural || scopedSessions.contains(where: \.includesEEG)
        }
    }

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(title)
                            .font(.largeTitle.bold())
                        ProfileNameLabel(name: profileName, profileID: profileID)
                            .font(.headline)
                            .foregroundStyle(AppPalette.cyan)
                        Text(scopeDescription)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    if case .fullReview = mode {
                        sessionCountCard
                        motivationalCard
                    } else {
                        sessionCountCard
                        if let openRecording {
                            Menu {
                                ForEach(scopedSessions) { recording in
                                    Button(recording.startedAt.formatted(date: .omitted, time: .standard)) {
                                        openRecording(recording.id)
                                    }
                                }
                            } label: {
                                Label("Choose a recording to view", systemImage: "clock")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity).padding()
                                    .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 12))
                            }
                            .disabled(scopedSessions.isEmpty)
                        }
                        if reviewNavigation != nil {
                            Button(role: .destructive) {
                                showingDeleteConfirmation = true
                            } label: {
                                Label("Delete this day's session", systemImage: "trash")
                            }
                            .font(.caption)
                        }
                    }

                    if scopedSessions.isEmpty {
                        ContentUnavailableView(
                            "No sessions to display",
                            systemImage: "chart.xyaxis.line",
                            description: Text("Recorded session summaries will appear here.")
                        )
                        .padding(.vertical, 30)
                    } else {
                        LazyVStack(spacing: 14) {
                            ForEach(displayedCategories) { category in
                                Button {
                                    selectedCategory = category
                                } label: {
                                    DashboardCategoryCard(
                                        category: category,
                                        sessions: scopedSessions
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                }
                .padding(20)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if case .trend = mode {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .destructive) {
                        showingDeleteConfirmation = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel("Delete this session")
                }
            }
        }
        .sheet(item: $selectedCategory) { category in
            VStack(spacing: 0) {
                if reviewNavigation != nil {
                    AppHeader().padding().background(AppPalette.background)
                }
                NavigationStack {
                    DashboardCategoryDetail(
                        category: category,
                        mode: mode,
                        sessions: scopedSessions,
                        openRecording: openRecording.map { action in
                            { id in selectedCategory = nil; action(id) }
                        }
                    )
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let reviewNavigation {
                    VStack(spacing: 0) {
                        if let profileID {
                            SendSummaryReportButton(enabled: !scopedSessions.isEmpty) {
                                let scope: SummaryReportScope = switch mode {
                                case .fullReview: .weekly
                                case .trend(_, let sessionID): .daily(sessionID)
                                }
                                return try SummaryReportDocument.make(
                                    scope: scope, profileID: profileID, profileName: profileName,
                                    recordings: allSessions, participantSessions: participantSessions
                                )
                            }
                        }
                        ReviewBottomNavigation(actions: ReviewNavigationActions(
                            home: { selectedCategory = nil; reviewNavigation.home() },
                            trends: { selectedCategory = nil; reviewNavigation.trends() },
                            collect: { selectedCategory = nil; reviewNavigation.collect() },
                            profile: reviewNavigation.profile.map { action in
                                { selectedCategory = nil; action() }
                            }
                        ))
                    }
                }
            }
        }
        .confirmationDialog(
            "Delete this session?",
            isPresented: $showingDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete session and its data files", role: .destructive) {
                deleteCurrentSession()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All scans and saved recording files in this session will be permanently deleted.")
        }
        .alert("Could not delete session", isPresented: $showingDeleteError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteErrorMessage)
        }
    }

    private var scopeDescription: String {
        return switch mode {
        case .trend:
            if let first = scopedSessions.first {
                "\(first.startedAt.formatted(date: .complete, time: .omitted))"
            } else {
                "Scans within the selected day's session"
            }
        case .fullReview:
            if let latest = scopedSessions.last {
                "Across recorded sessions · latest scan: \(latest.startedAt.formatted(date: .complete, time: .omitted))"
            } else {
                "All recorded sessions for this profile"
            }
        }
    }

    private var sessionCountCard: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform.path")
                .font(.title2)
                .foregroundStyle(AppPalette.cyan)
            VStack(alignment: .leading, spacing: 3) {
                Text(mode.isFullReview
                     ? "\(sessionGroupCount) \(sessionGroupCount == 1 ? "session" : "sessions")"
                     : "\(scopedSessions.count) \(scopedSessions.count == 1 ? "recording" : "recordings") so far today")
                    .font(.headline)
                Text(mode.isFullReview ? "Weekly trends across sessions · \(sessions.count) scans" : "Daily trends within this session")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding()
        .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))
    }

    private var sessionGroupCount: Int {
        let explicitIDs = Set(scopedSessions.compactMap(\.participantSessionID))
        let unassignedDays = Set(scopedSessions.filter { $0.participantSessionID == nil }.map {
            Calendar.current.startOfDay(for: $0.startedAt)
        })
        return explicitIDs.count + unassignedDays.count
    }

    private func deleteCurrentSession() {
        guard case .trend(let profileID, let sessionKey) = mode else { return }
        let selectedGroup = participantSessions.first { $0.id == sessionKey }
        let scansToDelete: [RecordingSession]
        if let selectedGroup {
            scansToDelete = allSessions.filter {
                $0.profileID == profileID && $0.participantSessionID == selectedGroup.id
            }
        } else if let anchor = allSessions.first(where: { $0.id == sessionKey }) {
            scansToDelete = allSessions.filter {
                $0.profileID == profileID &&
                    $0.participantSessionID == nil &&
                    Calendar.current.isDate($0.startedAt, inSameDayAs: anchor.startedAt)
            }
        } else {
            deleteErrorMessage = "The selected session could not be found."
            showingDeleteError = true
            return
        }

        do {
            let documents = try FileManager.default.url(
                for: .documentDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: false
            )
            let recordingsRoot = documents
                .appendingPathComponent("fNIIRSRecordings", isDirectory: true)
                .appendingPathComponent(profileID.uuidString, isDirectory: true)

            if selectedGroup != nil {
                let sessionDirectory = recordingsRoot.appendingPathComponent(sessionKey.uuidString, isDirectory: true)
                if FileManager.default.fileExists(atPath: sessionDirectory.path) {
                    try FileManager.default.removeItem(at: sessionDirectory)
                }
            }

            let scanDirectories = Set(scansToDelete.flatMap { scan in
                [scan.nirsFilePath, scan.eegFilePath].compactMap { path -> URL? in
                    guard let path else { return nil }
                    let fileURL = URL(fileURLWithPath: path).standardizedFileURL
                    guard fileURL.path.hasPrefix(recordingsRoot.standardizedFileURL.path + "/") else { return nil }
                    return fileURL.deletingLastPathComponent()
                }
            })
            for directory in scanDirectories where FileManager.default.fileExists(atPath: directory.path) {
                    try FileManager.default.removeItem(at: directory)
            }

            for scan in scansToDelete {
                modelContext.delete(scan)
            }
            if let selectedGroup { modelContext.delete(selectedGroup) }
            try modelContext.save()
            onSessionDeleted?()
        } catch {
            modelContext.rollback()
            deleteErrorMessage = "Session data could not be fully deleted: \(error.localizedDescription)"
            showingDeleteError = true
        }
    }

    private var motivationalCard: some View {
        let message = motivationalMessage(for: scopedSessions)
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: "sparkles")
                .font(.title2)
                .foregroundStyle(.yellow)
            Text(message)
                .font(.headline)
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding()
        .background(AppPalette.card.opacity(0.9), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.yellow.opacity(0.25)))
    }

    private func motivationalMessage(for sessions: [DashboardSession]) -> String {
        let dated = Dictionary(grouping: sessions) {
            Calendar.current.startOfDay(for: $0.startedAt)
        }
        let days = dated.keys.sorted(by: >)
        var streak = 0
        var expectedDay: Date?
        for day in days {
            if let expectedDay, Calendar.current.isDate(day, inSameDayAs: expectedDay) {
                streak += 1
            } else if streak == 0 {
                streak = 1
            } else {
                break
            }
            expectedDay = Calendar.current.date(byAdding: .day, value: -1, to: day)
        }

        if streak >= 2 {
            return "\(streak) days in a row—GREAT JOB! Consistency is a powerful habit."
        }

        let baseline = sessions.first?.summaryMetrics
        let latest = sessions.last?.summaryMetrics
        if let initialFlow = DashboardMetric.bloodFlow.value(in: baseline),
           let latestFlow = DashboardMetric.bloodFlow.value(in: latest),
           latestFlow > initialFlow {
            return "Your blood-flow estimate is trending up. Excellent—keep building your routine!"
        }
        if sessions.count >= 3 {
            return "You’ve completed \(sessions.count) sessions. Every check-in helps you learn more about your trends."
        }
        let messages = [
            "Great job checking in. Small, steady steps add up!",
            "You’re building a healthy routine—keep it going!",
            "Thanks for making time for your brain health today. Keep up the great work!",
        ]
        return messages[sessions.count % messages.count]
    }
}

private extension HealthDashboardMode {
    var isFullReview: Bool {
        if case .fullReview = self { return true }
        return false
    }
}

private struct DashboardCategoryCard: View {
    let category: DashboardCategory
    let sessions: [DashboardSession]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                DashboardCategoryGraphic(
                    category: category,
                    level: categoryActivityLevel(category, metrics: sessions.last?.summaryMetrics)
                )
                .frame(width: 64, height: 54)
                VStack(alignment: .leading, spacing: 4) {
                    Text(category.title)
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text(category.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let latest = sessions.last {
                        Text("Latest · \(latest.startedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption2)
                            .foregroundStyle(AppPalette.cyan)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
            }

            if category == .cognitive {
                cognitiveSummary
            } else {
                DashboardSparkline(sessions: sessions, metrics: category.metrics, color: category.color)
                    .frame(height: 74)

                ForEach(category.metrics) { metric in
                    HStack(spacing: 8) {
                        Circle().fill(metric.color).frame(width: 7, height: 7)
                        Text(metric.title)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(metric.formatted(metric.value(in: sessions.last?.summaryMetrics)))
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white)
                        BaselineChange(metric: metric, sessions: sessions, compact: true)
                    }
                }
            }
        }
        .padding(16)
        .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(category.color.opacity(0.2)))
    }

    @ViewBuilder
    private var cognitiveSummary: some View {
        let runs = sessions.flatMap(\.cognitiveTaskRuns).sorted { $0.startedAt < $1.startedAt }
        if !runs.isEmpty {
            ForEach(DashboardCognitiveTaskKind.allCases) { kind in
                let taskRuns = runs.filter { $0.kind == kind }
                if !taskRuns.isEmpty {
                    DashboardTaskTrendPreview(kind: kind, runs: taskRuns)
                }
            }
            Text("\(runs.count) task runs · trends are separated by task type")
                .font(.caption2)
                .foregroundStyle(.secondary)
        } else {
            Text("No cognitive task results have been recorded yet.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

}

private struct DashboardTaskTrendPreview: View {
    let kind: DashboardCognitiveTaskKind
    let runs: [DashboardCognitiveTaskRun]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(kind.title)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(runs.count) \(runs.count == 1 ? "run" : "runs")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            DashboardCognitiveTrendLine(
                title: kind.scoreTitle,
                values: runs.map(\.scorePercent),
                color: .orange,
                formattedValue: { String(format: "%.0f%%", $0) }
            )
            if runs.contains(where: { $0.timeMilliseconds != nil }) {
                DashboardCognitiveTrendLine(
                    title: kind.timeTitle,
                    values: runs.compactMap(\.timeMilliseconds),
                    color: AppPalette.cyan,
                    formattedValue: { kind == .trails
                        ? String(format: "%.2f s", $0 / 1_000)
                        : String(format: "%.0f ms", $0)
                    }
                )
            }
        }
        .padding(10)
        .background(AppPalette.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct DashboardCognitiveTrendLine: View {
    let title: String
    let values: [Double]
    let color: Color
    let formattedValue: (Double) -> String

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 112, alignment: .leading)
                .lineLimit(2)
            SparklinePath(values: values)
                .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                .frame(height: 30)
                .overlay {
                    if values.count == 1 {
                        Circle().fill(color).frame(width: 6, height: 6)
                    }
                }
            Text(values.last.map(formattedValue) ?? "—")
                .font(.caption.weight(.semibold).monospacedDigit())
                .frame(width: 62, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) trend across \(values.count) runs")
    }
}

private struct MonochromeBrain: View {
    let color: Color

    var body: some View {
        ZStack {
            Image("BrainUnderLay")
                .resizable()
                .scaledToFit()
                .colorMultiply(color)
                .blendMode(.screen)
            Image("BrainActivityGlobal")
                .resizable()
                .scaledToFit()
                .colorMultiply(color)
                .blendMode(.screen)
                .opacity(0.25)
        }
        .accessibilityHidden(true)
    }
}

private struct DashboardCategoryGraphic: View {
    let category: DashboardCategory
    let level: Double?

    var body: some View {
        if category == .cardiovascular {
            SystemicHeartImage(level: level)
        } else {
            MonochromeBrain(color: category.color)
        }
    }
}

private func categoryActivityLevel(
    _ category: DashboardCategory,
    metrics: SessionSummaryMetrics?
) -> Double? {
    let levels = category.metrics.compactMap { metric in
        metric.activityLevel(for: metric.value(in: metrics))
    }
    guard !levels.isEmpty else { return nil }
    return levels.reduce(0, +) / Double(levels.count)
}

private struct DashboardSparkline: View {
    let sessions: [DashboardSession]
    let metrics: [DashboardMetric]
    let color: Color

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(AppPalette.background.opacity(0.75))
                ForEach(metrics) { metric in
                    let values = sessions.compactMap { metric.value(in: $0.summaryMetrics) }
                    SparklinePath(values: values)
                        .stroke(metric.color.opacity(0.95), style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                        .frame(width: width - 20, height: height - 20)
                        .padding(10)
                }
                if sessions.count == 1 {
                    Circle()
                        .fill(color)
                        .frame(width: 7, height: 7)
                }
            }
        }
        .accessibilityLabel("Trend graph across \(sessions.count) sessions")
    }
}

private struct SparklinePath: Shape {
    let values: [Double]

    func path(in rect: CGRect) -> Path {
        guard values.count > 1 else { return Path() }
        let low = values.min() ?? 0
        let high = values.max() ?? 1
        let range = max(high - low, abs(high) * 0.02, 1e-9)
        var path = Path()
        for (index, value) in values.enumerated() {
            let x = rect.minX + CGFloat(index) / CGFloat(values.count - 1) * rect.width
            let normalized = (value - low) / range
            let y = rect.maxY - CGFloat(normalized) * rect.height
            let point = CGPoint(x: x, y: y)
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        return path
    }
}

private struct DashboardCategoryDetail: View {
    let category: DashboardCategory
    let mode: HealthDashboardMode
    let sessions: [DashboardSession]
    var openRecording: ((UUID) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 12) {
                        DashboardCategoryGraphic(
                            category: category,
                            level: categoryActivityLevel(category, metrics: sessions.last?.summaryMetrics)
                        )
                        .frame(width: 88, height: 72)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(category.title)
                                .font(.title2.bold())
                            Text(mode.isFullReview ? "Weekly trends across sessions" : "Daily trends within this session")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if category == .cognitive {
                        cognitiveTaskDetails
                    } else {
                        ForEach(category.metrics) { metric in
                            metricDetail(metric)
                        }
                    }
                }
                .padding(20)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(category.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    dismiss()
                } label: {
                    Label("Back", systemImage: "chevron.left")
                }
                .accessibilityLabel("Back")
            }
        }
    }

    private func metricDetail(_ metric: DashboardMetric) -> some View {
        let available = sessions
            .flatMap(\.summaryObservations)
            .filter { metric.value(in: $0.metrics) != nil }
            .sorted { $0.startedAt < $1.startedAt }
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(metric.title)
                    .font(.headline)
                Spacer()
                BaselineChange(
                    metric: metric,
                    baseline: metric.value(in: available.first?.metrics),
                    current: metric.value(in: available.last?.metrics),
                    compact: false
                )
            }

            if !mode.isFullReview {
                BrainRecordingStrip(
                    observations: sessions.filter {
                        ![.alpha, .beta, .alphaBeta].contains(metric) || $0.includesEEG
                    }.map {
                        BrainValueObservation(
                            id: $0.id, date: $0.startedAt, value: metric.value(in: $0.summaryMetrics),
                            unavailableMessage: [.alpha, .beta, .alphaBeta].contains(metric)
                                && metric.value(in: $0.summaryMetrics) == nil ? $0.eegUnavailableMessage : nil
                        )
                    },
                    title: metric.title, color: metric.color, brainHeight: 75,
                    visualization: category == .cardiovascular ? .heart : .brain,
                    level: { metric.activityLevel(for: $0) },
                    formatted: metric.formatted,
                    select: openRecording
                )
                Text(category == .cardiovascular
                     ? "Whole-recording systemic values shown with a heart indicator; not a brain map."
                     : "Whole-recording values illustrated in both frontal ROIs; not a spatial map.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            DashboardLineChart(observations: available, metric: metric)
                .frame(height: 150)

            HStack {
                Text("Recording")
                Spacer()
                Text("Value")
                Spacer()
                Text("vs first")
            }
            .font(.caption2.weight(.bold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)

            if available.isEmpty {
                Text("No \(metric.title.lowercased()) values are available for these sessions.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(available) { observation in
                    let isBaseline = observation.id == available.first?.id
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(observation.isTaskRest
                                ? "Cognitive-task rest"
                                : isBaseline
                                    ? "Baseline scan"
                                    : observation.startedAt.formatted(date: .abbreviated, time: .shortened))
                                .lineLimit(1)
                            if observation.isTaskRest {
                                Text(observation.startedAt.formatted(date: .abbreviated, time: .shortened))
                                    .font(.system(size: 9))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 4)
                        Text(metric.formatted(metric.value(in: observation.metrics)))
                            .monospacedDigit()
                        Spacer(minLength: 4)
                        if isBaseline {
                            Text("—")
                                .foregroundStyle(.secondary)
                        } else {
                            BaselineChange(
                                metric: metric,
                                baseline: metric.value(in: available.first?.metrics),
                                current: metric.value(in: observation.metrics),
                                compact: true
                            )
                        }
                    }
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 7)
                    .background(available.firstIndex(where: { $0.id == observation.id }).map { $0.isMultiple(of: 2) } == true
                        ? AppPalette.background.opacity(0.65)
                        : .clear)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                }
            }

            if metric.higherIsBetter == nil {
                Text("Change is shown relative to the first available value; a preferred direction has not been assigned.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder
    private var cognitiveTaskDetails: some View {
        let runs = sessions.flatMap(\.cognitiveTaskRuns).sorted { $0.startedAt < $1.startedAt }
        if runs.isEmpty {
            ContentUnavailableView(
                "No cognitive task results",
                systemImage: category.symbol,
                description: Text("Go-No-Go, N-back, Memory, and Trails performance will appear here after a task is completed.")
            )
        } else {
            ForEach(DashboardCognitiveTaskKind.allCases) { kind in
                let taskRuns = runs.filter { $0.kind == kind }
                if !taskRuns.isEmpty {
                    NavigationLink {
                        DashboardCognitiveTaskDetail(kind: kind, runs: taskRuns)
                    } label: {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Label(kind.title, systemImage: kind.symbol)
                                    .font(.headline)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.bold())
                                    .foregroundStyle(.secondary)
                            }
                            DashboardTaskTrendPreview(kind: kind, runs: taskRuns)
                                .foregroundStyle(.primary)
                        }
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder
    private var legacyCognitiveTaskDetails: some View {
        let tasks = sessions
            .flatMap(\.cognitiveTasks)
            .sorted { $0.startedAt < $1.startedAt }
        let nBackTasks = sessions
            .flatMap(\.nBackTasks)
            .sorted { $0.startedAt < $1.startedAt }
        let memoryTasks = sessions
            .flatMap(\.memoryTasks)
            .sorted { $0.startedAt < $1.startedAt }
        let trailMakingTasks = sessions
            .flatMap(\.trailMakingTasks)
            .sorted { $0.startedAt < $1.startedAt }
        if tasks.isEmpty && nBackTasks.isEmpty && memoryTasks.isEmpty && trailMakingTasks.isEmpty {
            ContentUnavailableView(
                "No cognitive task results",
                systemImage: category.symbol,
                description: Text("Go-No-Go, N-back, Memory, and Trails performance will appear here after a task is completed.")
            )
        } else {
            ForEach(tasks.indices, id: \.self) { index in
                let task = tasks[index]
                VStack(alignment: .leading, spacing: 9) {
                    Text("\(task.difficulty?.title ?? "Easy") Go-No-Go · \(task.startedAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.headline)
                    resultLine("Accuracy", value: String(format: "%.1f%%", task.percentCorrect))
                    resultLine(
                        "Average correct Go reaction",
                        value: task.averageReactionTimeMilliseconds.map { String(format: "%.0f ms", $0) } ?? "—"
                    )
                    resultLine("Correct responses", value: "\(task.correctTrials) / \(task.totalTrials)")
                    resultLine("Go / No-Go trials", value: "\(task.goTrials) / \(task.noGoTrials)")
                    let sameLevelTasks = tasks.filter { $0.difficulty == task.difficulty }
                    if let baseline = sameLevelTasks.first, baseline.startedAt < task.startedAt {
                        resultLine(
                            "Accuracy vs first task",
                            value: String(format: "%+.1f percentage points", task.percentCorrect - baseline.percentCorrect)
                        )
                        if let initialRT = baseline.averageReactionTimeMilliseconds,
                           let currentRT = task.averageReactionTimeMilliseconds {
                            resultLine(
                                "Reaction vs first task",
                                value: String(format: "%+.0f ms", currentRT - initialRT)
                            )
                        }
                    } else {
                        Text("First task in this review period")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    taskActivityReview(for: task.startedAt)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))
            }
            ForEach(nBackTasks.indices, id: \.self) { index in
                let task = nBackTasks[index]
                let sameLevelTasks = nBackTasks.filter { $0.level == task.level }
                VStack(alignment: .leading, spacing: 9) {
                    Text("N-back · \(task.level.title) · \(task.startedAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.headline)
                    resultLine("Accuracy", value: String(format: "%.1f%%", task.percentCorrect))
                    resultLine(
                        "Average target reaction",
                        value: task.averageReactionTimeMilliseconds.map { String(format: "%.0f ms", $0) } ?? "—"
                    )
                    resultLine("Correct responses", value: "\(task.correctTrials) / \(task.totalTrials)")
                    resultLine("Target trials", value: "\(task.targetTrials)")
                    if let baseline = sameLevelTasks.first, baseline.startedAt < task.startedAt {
                        resultLine(
                            "Accuracy vs first \(task.level.rawValue)-back task",
                            value: String(format: "%+.1f percentage points", task.percentCorrect - baseline.percentCorrect)
                        )
                        if let firstRT = baseline.averageReactionTimeMilliseconds,
                           let currentRT = task.averageReactionTimeMilliseconds {
                            resultLine(
                                "Reaction vs first task",
                                value: String(format: "%+.0f ms", currentRT - firstRT)
                            )
                        }
                    } else {
                        Text("First \(task.level.rawValue)-back task in this review period")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    taskActivityReview(for: task.startedAt)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))
            }
            ForEach(memoryTasks.indices, id: \.self) { index in
                let task = memoryTasks[index]
                let sameLevelTasks = memoryTasks.filter { $0.level == task.level }
                VStack(alignment: .leading, spacing: 9) {
                    Text("Memory · \(task.level.title) · \(task.startedAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.headline)
                    resultLine("Accuracy", value: String(format: "%.1f%%", task.percentCorrect))
                    resultLine(
                        "Average target reaction",
                        value: task.averageReactionTimeMilliseconds.map { String(format: "%.0f ms", $0) } ?? "—"
                    )
                    resultLine("Correct responses", value: "\(task.correctTrials) / \(task.totalTrials)")
                    resultLine("Target objects", value: "\(task.targetTrials)")
                    resultLine("Study sets", value: "\(task.blocks.count)")
                    if let baseline = sameLevelTasks.first, baseline.startedAt < task.startedAt {
                        resultLine(
                            "Accuracy vs first game",
                            value: String(format: "%+.1f percentage points", task.percentCorrect - baseline.percentCorrect)
                        )
                        if let firstRT = baseline.averageReactionTimeMilliseconds,
                           let currentRT = task.averageReactionTimeMilliseconds {
                            resultLine("Reaction vs first game", value: String(format: "%+.0f ms", currentRT - firstRT))
                        }
                    } else {
                        Text("First \(task.level.title.lowercased()) Memory game in this review period")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    taskActivityReview(for: task.startedAt)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))
            }
            ForEach(trailMakingTasks.indices, id: \.self) { index in
                let task = trailMakingTasks[index]
                let sameLevelTasks = trailMakingTasks.filter { $0.level == task.level }
                VStack(alignment: .leading, spacing: 9) {
                    Text("Trails · \(task.level.title) · \(task.startedAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.headline)
                    resultLine("Puzzles completed", value: "\(task.completedPuzzles) / \(task.totalPuzzles)")
                    resultLine("Accuracy / completion rate", value: String(format: "%.1f%%", task.percentComplete))
                    resultLine("Incorrect selections", value: "\(task.incorrectResponses)")
                    resultLine(
                        "Average completion reaction",
                        value: task.averageCompletionTimeMilliseconds.map { String(format: "%.2f s", $0 / 1_000) } ?? "—"
                    )
                    if let baseline = sameLevelTasks.first, baseline.startedAt < task.startedAt {
                        resultLine(
                            "Completion vs first task",
                            value: String(format: "%+.1f percentage points", task.percentComplete - baseline.percentComplete)
                        )
                        if let firstTime = baseline.averageCompletionTimeMilliseconds,
                           let currentTime = task.averageCompletionTimeMilliseconds {
                            resultLine("Time vs first task", value: String(format: "%+.2f s", (currentTime - firstTime) / 1_000))
                        }
                    } else {
                        Text("First \(task.level.title) Trails task in this review period")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    taskActivityReview(for: task.startedAt)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }

    private func resultLine(_ title: String, value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).monospacedDigit()
        }
        .font(.subheadline)
    }

    @ViewBuilder
    private func taskActivityReview(for startedAt: Date) -> some View {
        if let activity = sessions.compactMap({ $0.taskActivities[startedAt] }).first {
            VStack(alignment: .leading, spacing: 8) {
                TaskGLMSummaryView(
                    analysis: activity.analysis,
                    errorMessage: activity.errorMessage
                        ?? (activity.analysis == nil && activity.device != .cognitiveOnly
                            ? "No saved task activation analysis is available for this recording."
                            : nil),
                    device: activity.device,
                    isDeviceFree: activity.device == .cognitiveOnly
                )
                if activity.device != .cognitiveOnly && !activity.hasSummaryMetrics {
                    Label(
                        "Rest-period health metrics are unavailable\(activity.summaryError.map { ": \($0)" } ?? ".")",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(AppPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else {
            Text("No brain activity results are linked to this task run.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

}

private struct DashboardCognitiveTaskDetail: View {
    let kind: DashboardCognitiveTaskKind
    let runs: [DashboardCognitiveTaskRun]

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    DashboardTaskTrendPreview(kind: kind, runs: runs)
                    Text(kind == .trails
                        ? "Trails time is the time to complete the puzzles, not a prompt reaction time."
                        : "Reaction time is measured from stimulus presentation to response and averages only correct target responses.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    ForEach(runs.reversed()) { run in
                        VStack(alignment: .leading, spacing: 10) {
                            Text("\(run.level) · \(run.startedAt.formatted(date: .abbreviated, time: .shortened))")
                                .font(.headline)
                            cognitiveResultLine(kind.scoreTitle, value: String(format: "%.1f%%", run.scorePercent))
                            cognitiveResultLine(
                                kind.timeTitle,
                                value: run.timeMilliseconds.map {
                                    kind == .trails
                                        ? String(format: "%.2f s", $0 / 1_000)
                                        : String(format: "%.0f ms", $0)
                                } ?? "—"
                            )
                            ForEach(run.results) { result in
                                cognitiveResultLine(result.title, value: result.value)
                            }
                            if let activity = run.activity {
                                TaskGLMSummaryView(
                                    analysis: activity.analysis,
                                    errorMessage: activity.errorMessage
                                        ?? (activity.analysis == nil && activity.device != .cognitiveOnly
                                            ? "No saved task activation analysis is available for this recording."
                                            : nil),
                                    device: activity.device,
                                    isDeviceFree: activity.device == .cognitiveOnly
                                )
                                if activity.device != .cognitiveOnly && !activity.hasSummaryMetrics {
                                    Label(
                                        "Rest-period health metrics are unavailable\(activity.summaryError.map { ": \($0)" } ?? ".")",
                                        systemImage: "exclamationmark.triangle.fill"
                                    )
                                    .font(.caption)
                                    .foregroundStyle(AppPalette.warning)
                                    .fixedSize(horizontal: false, vertical: true)
                                }
                            } else {
                                Text("No brain activity results are linked to this task run.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 16))
                    }
                }
                .padding(20)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("\(kind.title) Details")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func cognitiveResultLine(_ title: String, value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).monospacedDigit()
        }
        .font(.subheadline)
    }
}

private struct DashboardLineChart: View {
    let observations: [DashboardMetricObservation]
    let metric: DashboardMetric

    var body: some View {
        GeometryReader { geometry in
            let values = observations.compactMap { metric.value(in: $0.metrics) }
            let rect = CGRect(x: 42, y: 12, width: geometry.size.width - 56, height: geometry.size.height - 38)
            let low = values.min() ?? 0
            let high = values.max() ?? 1
            let padding = max((high - low) * 0.12, abs(high) * 0.02, 0.01)
            let axisLow = low - padding
            let axisHigh = high + padding
            let range = max(axisHigh - axisLow, 1e-9)

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 10).fill(AppPalette.background.opacity(0.7))
                ForEach(0..<4, id: \.self) { line in
                    let y = rect.minY + CGFloat(line) * rect.height / 3
                    Path { path in
                        path.move(to: CGPoint(x: rect.minX, y: y))
                        path.addLine(to: CGPoint(x: rect.maxX, y: y))
                    }
                    .stroke(.white.opacity(0.09), style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
                }
                if values.count > 1 {
                    Path { path in
                        for (index, value) in values.enumerated() {
                            let point = chartPoint(index: index, value: value, values: values, rect: rect, low: axisLow, range: range)
                            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
                        }
                    }
                    .stroke(metric.color, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                }
                ForEach(Array(values.enumerated()), id: \.offset) { index, value in
                    let point = chartPoint(index: index, value: value, values: values, rect: rect, low: axisLow, range: range)
                    Circle()
                        .fill(metric.color)
                        .frame(width: 8, height: 8)
                        .position(point)
                }
                Text(String(format: "%.1f", axisHigh))
                    .font(.system(size: 9, design: .rounded))
                    .foregroundStyle(.secondary)
                    .position(x: 22, y: rect.minY + 5)
                Text(String(format: "%.1f", axisLow))
                    .font(.system(size: 9, design: .rounded))
                    .foregroundStyle(.secondary)
                    .position(x: 22, y: rect.maxY - 5)
                Text("First")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .position(x: rect.minX + 5, y: rect.maxY + 18)
                Text(observations.last?.startedAt.formatted(date: .omitted, time: .shortened) ?? "")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .position(x: rect.maxX - 15, y: rect.maxY + 18)
            }
        }
        .accessibilityLabel("\(metric.title) trend over \(observations.count) recordings")
    }

    private func chartPoint(
        index: Int,
        value: Double,
        values: [Double],
        rect: CGRect,
        low: Double,
        range: Double
    ) -> CGPoint {
        let x = values.count > 1
            ? rect.minX + CGFloat(index) / CGFloat(values.count - 1) * rect.width
            : rect.midX
        let y = rect.maxY - CGFloat((value - low) / range) * rect.height
        return CGPoint(x: x, y: y)
    }
}

private struct BaselineChange: View {
    let metric: DashboardMetric
    let baseline: Double?
    let current: Double?
    let compact: Bool

    init(metric: DashboardMetric, sessions: [DashboardSession], compact: Bool) {
        self.init(
            metric: metric,
            baseline: sessions.first.flatMap { metric.value(in: $0.summaryMetrics) },
            current: sessions.last.flatMap { metric.value(in: $0.summaryMetrics) },
            compact: compact
        )
    }

    init(metric: DashboardMetric, baseline: Double?, current: Double?, compact: Bool) {
        self.metric = metric
        self.baseline = baseline
        self.current = current
        self.compact = compact
    }

    var body: some View {
        Group {
            if let baseline, let current, baseline.isFinite, current.isFinite, baseline != 0 {
                let change = (current - baseline) / abs(baseline) * 100
                let direction = metric.higherIsBetter.map { change == 0 || ($0 ? change > 0 : change < 0) }
                let image = change == 0 ? "arrow.right" : (change > 0 ? "arrow.up.right" : "arrow.down.right")
                HStack(spacing: 3) {
                    if direction != nil {
                        Image(systemName: image)
                        Text(String(format: "%+.0f%%", change))
                    } else {
                        Text(String(format: "%+.0f%%", change))
                    }
                }
                .font(compact ? .caption2.weight(.semibold) : .caption.weight(.semibold))
                .foregroundStyle(direction == true ? AppPalette.green : (direction == false ? AppPalette.warning : .secondary))
            } else {
                Text("—")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        guard let baseline, let current, baseline != 0 else { return "Change from baseline unavailable" }
        let change = (current - baseline) / abs(baseline) * 100
        guard let higherIsBetter = metric.higherIsBetter else {
            return String(format: "%.0f percent change from baseline", change)
        }
        let improved = change == 0 || (higherIsBetter ? change > 0 : change < 0)
        return String(format: "%.0f percent %@ from baseline", abs(change), improved ? "healthier" : "change")
    }
}
