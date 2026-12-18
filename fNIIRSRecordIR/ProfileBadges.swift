import Foundation
import SwiftUI

enum ProfileBadgeCategory: String, CaseIterable {
    case recordingStreak, cognitive, quick, live

    var title: String {
        switch self {
        case .recordingStreak: "Daily Recording Streak"
        case .cognitive: "Cognitive Tests"
        case .quick: "2-Minute Scans"
        case .live: "Live Recordings"
        }
    }

    var symbol: String {
        switch self {
        case .recordingStreak: "flame.fill"
        case .cognitive: "brain.head.profile"
        case .quick: "timer"
        case .live: "waveform.path.ecg"
        }
    }

    var color: Color {
        switch self {
        case .recordingStreak: .orange
        case .cognitive: .teal
        case .quick: .cyan
        case .live: .purple
        }
    }

    var isStreak: Bool { self == .recordingStreak }
}

struct ProfileBadge: Identifiable, Equatable {
    let category: ProfileBadgeCategory
    let milestone: Int
    let earnedAt: Date

    var id: String { "\(category.rawValue)-\(milestone)" }
    var title: String {
        "\(milestone) \(category.isStreak ? "Consecutive Days" : "Recordings")"
    }
    var accessibilityTitle: String { "\(category.title): \(title)" }
}

struct ProfileBadgeSummary {
    let earned: [ProfileBadge]
    let progress: [ProfileBadgeCategory: Int]

    init(
        profileID: UUID,
        recordings: [RecordingSession],
        now: Date = .now,
        calendar: Calendar = .current
    ) {
        let scans = recordings.filter { $0.profileID == profileID && $0.startedAt <= now }
        var awards: [ProfileBadge] = []
        var totals: [ProfileBadgeCategory: Int] = [:]
        for category in ProfileBadgeCategory.allCases {
            let dates: [Date]
            switch category {
            case .recordingStreak: dates = scans.map(\.startedAt)
            case .cognitive: dates = scans.filter { $0.recordingClassification.kind == .cognitive }.map(\.startedAt)
            case .quick: dates = scans.filter { $0.recordingClassification.kind == .quick }.map(\.startedAt)
            case .live: dates = scans.filter { $0.recordingClassification.kind == .live }.map(\.startedAt)
            }
            let sorted = dates.sorted()
            if category.isStreak {
                // Compare calendar days, not 24-hour intervals, so DST and repeat scans do not break streaks.
                var previousDay: Date?
                var streak = 0
                var best = 0
                for date in sorted {
                    let day = calendar.startOfDay(for: date)
                    if day == previousDay { continue }
                    streak = previousDay.flatMap { calendar.date(byAdding: .day, value: 1, to: $0) } == day
                        ? streak + 1 : 1
                    if Self.isMilestone(streak), streak > best {
                        awards.append(ProfileBadge(category: category, milestone: streak, earnedAt: date))
                    }
                    best = max(best, streak)
                    previousDay = day
                }
                totals[category] = best
            } else {
                totals[category] = sorted.count
                for (index, date) in sorted.enumerated() where Self.isMilestone(index + 1) {
                    awards.append(ProfileBadge(category: category, milestone: index + 1, earnedAt: date))
                }
            }
        }
        earned = awards
        progress = totals
    }

    static func isMilestone(_ value: Int) -> Bool {
        value == 2 || value == 5 || value == 10 || (value >= 20 && value.isMultiple(of: 10))
    }

    static func nextMilestone(after value: Int) -> Int {
        if value < 2 { return 2 }
        if value < 5 { return 5 }
        if value < 10 { return 10 }
        return (value / 10 + 1) * 10
    }

    var featured: [ProfileBadge] {
        let highestByCategory = Dictionary(grouping: earned, by: \.category).values.compactMap {
            $0.max { $0.milestone < $1.milestone }
        }
        return Array(highestByCategory.sorted {
            if $0.milestone != $1.milestone { return $0.milestone > $1.milestone }
            if $0.earnedAt != $1.earnedAt { return $0.earnedAt > $1.earnedAt }
            return $0.category.rawValue < $1.category.rawValue
        }.prefix(3))
    }
}

private struct ProfileBadgeCatalogKey: EnvironmentKey {
    static let defaultValue: [UUID: [ProfileBadge]] = [:]
}

private struct BadgeProfileIDKey: EnvironmentKey {
    static let defaultValue: UUID? = nil
}

extension EnvironmentValues {
    var profileBadgeCatalog: [UUID: [ProfileBadge]] {
        get { self[ProfileBadgeCatalogKey.self] }
        set { self[ProfileBadgeCatalogKey.self] = newValue }
    }
    var badgeProfileID: UUID? {
        get { self[BadgeProfileIDKey.self] }
        set { self[BadgeProfileIDKey.self] = newValue }
    }
}

struct ProfileBadgeIcons: View {
    let profileID: UUID?
    @Environment(\.profileBadgeCatalog) private var catalog
    @Environment(\.badgeProfileID) private var selectedProfileID

    var body: some View {
        if let id = profileID ?? selectedProfileID {
            HStack(spacing: 6) {
                ForEach(catalog[id] ?? []) { badge in
                    HStack(spacing: 3) {
                        Image(systemName: "seal.fill")
                            .overlay {
                                Image(systemName: badge.category.symbol)
                                    .scaleEffect(0.5)
                                    .foregroundStyle(.black)
                            }
                        Text("\(badge.milestone)").monospacedDigit().fontWeight(.semibold)
                    }
                    .foregroundStyle(badge.category.color)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(badge.category.color.opacity(0.14), in: Capsule())
                    .overlay(Capsule().strokeBorder(badge.category.color.opacity(0.7), lineWidth: 1))
                    .fixedSize()
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(badge.accessibilityTitle)
                }
            }
        }
    }
}

struct ProfileNameLabel: View {
    let name: String
    var profileID: UUID? = nil
    var prefix = ""
    var suffix = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    Text(prefix + name).lineLimit(1).fixedSize()
                    Spacer(minLength: 16)
                    ProfileBadgeIcons(profileID: profileID)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(prefix + name).fixedSize(horizontal: false, vertical: true)
                    ProfileBadgeIcons(profileID: profileID)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            if !suffix.isEmpty {
                Text(suffix.trimmingCharacters(in: .whitespaces))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

struct ProfileBadgeCollection: View {
    let summary: ProfileBadgeSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Recording achievements", systemImage: "seal.fill")
                .font(.headline).foregroundStyle(AppPalette.cyan)
            Text(summary.earned.isEmpty
                 ? "Your first badge is two recordings away."
                 : "You've earned \(summary.earned.count) badges. Each recording adds to your progress.")
                .font(.subheadline)
            ForEach(ProfileBadgeCategory.allCases, id: \.self) { category in
                VStack(alignment: .leading, spacing: 7) {
                    Label(category.title, systemImage: category.symbol)
                        .font(.subheadline.bold()).foregroundStyle(category.color)
                    let awards = summary.earned.filter { $0.category == category }
                    if !awards.isEmpty {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 100))], spacing: 8) {
                            ForEach(awards) { badge in
                                VStack(spacing: 5) {
                                    Image(systemName: "seal.fill")
                                        .font(.title).foregroundStyle(category.color)
                                        .overlay(Text("\(badge.milestone)").font(.caption.bold()).foregroundStyle(.black))
                                    Text(badge.title).font(.caption).multilineTextAlignment(.center)
                                    Text(badge.earnedAt.formatted(date: .abbreviated, time: .omitted))
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(8)
                                .background(category.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }
                    let value = summary.progress[category] ?? 0
                    Text("\(category.isStreak ? "Best streak" : "Total"): \(value). Next badge: \(ProfileBadgeSummary.nextMilestone(after: value))\(category.isStreak ? " consecutive days" : "").")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("Badges recognize consistency, not health outcomes. Past streak awards stay earned while their saved history is retained. Milestones: 2, 5, 10, then every 10.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.vertical, 8)
    }
}
