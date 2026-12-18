import SwiftData
import SwiftUI
import UIKit

struct SessionSelectionScreen: View {
    let profileID: UUID
    let onSelect: (UUID) -> Void

    @Query(sort: \ParticipantSession.startedAt) private var sessions: [ParticipantSession]
    @State private var showingNewSessionConfirmation = false
    @Environment(\.modelContext) private var modelContext
    @State private var errorMessage: String?

    private var todaysSessions: [ParticipantSession] {
        sessions
            .filter {
                $0.profileID == profileID &&
                    Calendar.current.isDateInToday($0.startedAt)
            }
            .sorted { $0.startedAt < $1.startedAt }
    }

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 16) {
                Text("Choose your session")
                    .font(.largeTitle.bold())
                Text("Continue today’s session, or start a separate session.")
                    .foregroundStyle(.secondary)

                ForEach(todaysSessions) { session in
                    Button {
                        onSelect(session.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Continue Session from Today")
                                .font(.headline)
                            Text(session.startedAt.formatted(date: .complete, time: .shortened))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                    }
                    .buttonStyle(PrimaryActionStyle())
                }

                Button {
                    createSession()
                } label: {
                    Label("Create New Session", systemImage: "plus")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding()
                }
                .buttonStyle(SecondaryActionStyle())

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(AppPalette.warning)
                }
                Spacer()
            }
            .padding()
            .frame(maxWidth: 620)
        }
        .navigationTitle("Session")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func createSession() {
        let session = ParticipantSession(profileID: profileID)
        modelContext.insert(session)
        do {
            try modelContext.save()
            onSelect(session.id)
        } catch {
            modelContext.rollback()
            errorMessage = "The new session could not be saved: \(error.localizedDescription)"
        }
    }
}

struct SessionReviewSelectionScreen: View {
    private struct Entry: Identifiable {
        let id: UUID
        let startedAt: Date
        let scanCount: Int
        let isLegacyGroup: Bool
    }

    let profileID: UUID
    let onSelect: (UUID) -> Void

    @Query(sort: \ParticipantSession.startedAt) private var participantSessions: [ParticipantSession]
    @Query(sort: \RecordingSession.startedAt) private var scans: [RecordingSession]

    private var entries: [Entry] {
        let profileScans = scans.filter { $0.profileID == profileID }
        let explicit = participantSessions
            .filter { $0.profileID == profileID }
            .compactMap { session -> Entry? in
                let count = profileScans.filter { $0.participantSessionID == session.id }.count
                guard count > 0 else { return nil }
                return Entry(id: session.id, startedAt: session.startedAt, scanCount: count, isLegacyGroup: false)
            }

        let unassigned = Dictionary(grouping: profileScans.filter { $0.participantSessionID == nil }) {
            Calendar.current.startOfDay(for: $0.startedAt)
        }
        let legacy = unassigned.values.compactMap { dayScans -> Entry? in
            guard let first = dayScans.min(by: { $0.startedAt < $1.startedAt }) else { return nil }
            return Entry(id: first.id, startedAt: first.startedAt, scanCount: dayScans.count, isLegacyGroup: true)
        }
        return (explicit + legacy).sorted { $0.startedAt > $1.startedAt }
    }

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Choose a day")
                        .font(.largeTitle.bold())
                    Text("Select a day's session to view daily trends across its scans.")
                        .foregroundStyle(.secondary)
                    ForEach(entries) { entry in
                        Button {
                            onSelect(entry.id)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(entry.startedAt.formatted(date: .complete, time: .shortened))
                                        .font(.headline)
                                    Text("\(entry.scanCount) \(entry.scanCount == 1 ? "scan" : "scans")")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .foregroundStyle(.secondary)
                            }
                            .padding()
                            .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 14))
                        }
                        .buttonStyle(.plain)
                    }
                    if entries.isEmpty {
                        ContentUnavailableView(
                            "No sessions yet",
                            systemImage: "calendar",
                            description: Text("Recorded sessions will appear here.")
                        )
                    }
                }
                .padding()
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Daily Trends")
        .navigationBarTitleDisplayMode(.inline)
    }
}

