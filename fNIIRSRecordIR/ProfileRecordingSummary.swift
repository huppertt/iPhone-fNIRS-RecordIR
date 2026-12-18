import Foundation

enum RecordingKind: String, Codable, CaseIterable {
    case live, quick, cognitive
}

struct ProfileRecordingSummary {
    let totalScans: Int
    let totalSeconds: Double
    let activeDays: Int
    let liveScans: Int
    let quickScans: Int
    let cognitiveWithDevice: Int
    let cognitiveWithoutDevice: Int
    let estimatedLiveScans: Int
    let estimatedQuickScans: Int
    let unclassifiedScans: Int
    let streakDays: Int
    let recordedToday: Bool

    init(recordings: [RecordingSession], now: Date = .now, calendar: Calendar = .current) {
        totalScans = recordings.count
        totalSeconds = recordings.reduce(0) {
            $0 + ($1.durationSeconds.isFinite && $1.durationSeconds > 0 ? $1.durationSeconds : 0)
        }
        let days = Set(recordings.map { calendar.startOfDay(for: $0.startedAt) })
        activeDays = days.count
        let classifications = recordings.map(\.recordingClassification)
        liveScans = classifications.filter { $0.kind == .live }.count
        quickScans = classifications.filter { $0.kind == .quick }.count
        estimatedLiveScans = classifications.filter { $0.kind == .live && $0.estimated }.count
        estimatedQuickScans = classifications.filter { $0.kind == .quick && $0.estimated }.count
        cognitiveWithDevice = recordings.filter {
            $0.recordingClassification.kind == .cognitive && $0.device != .cognitiveOnly
        }.count
        cognitiveWithoutDevice = recordings.filter {
            $0.recordingClassification.kind == .cognitive && $0.device == .cognitiveOnly
        }.count
        unclassifiedScans = classifications.filter { $0.kind == nil }.count

        let today = calendar.startOfDay(for: now)
        recordedToday = days.contains(today)
        var day = recordedToday ? today : calendar.date(byAdding: .day, value: -1, to: today)
        var streak = 0
        while let current = day, days.contains(current) {
            streak += 1
            day = calendar.date(byAdding: .day, value: -1, to: current)
        }
        streakDays = streak
    }

    var streakMessage: String {
        if streakDays == 0 {
            return "Record today to start a new streak. Every recording is a step toward a consistent brain-health habit!"
        }
        if !recordedToday {
            return "Your \(streakDays)-day streak is alive! Record today to keep it going. A cognitive task without a device counts too."
        }
        return "Great work! You've recorded for \(streakDays) consecutive \(streakDays == 1 ? "day" : "days"). Come back tomorrow to keep your streak going!"
    }

    static func formattedDuration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "—" }
        let total = Int(seconds.rounded())
        let hours = total / 3_600
        let minutes = total % 3_600 / 60
        let remaining = total % 60
        return hours > 0 ? "\(hours) hr \(minutes) min \(remaining) sec"
            : minutes > 0 ? "\(minutes) min \(remaining) sec" : "\(remaining) sec"
    }
}
