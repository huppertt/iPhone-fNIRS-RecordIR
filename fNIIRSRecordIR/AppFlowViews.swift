import SwiftData
import SwiftUI

private enum AppRoute: Hashable {
    case profiles
    case review
    case devices(UUID)
    case quality(UUID, CaptureDevice)
    case sessionSelection(UUID, CaptureDevice, Bool, String)
    case sessionMode(UUID, UUID, CaptureDevice, Bool, String)
    case cognitiveTasks(UUID, UUID, CaptureDevice, Bool, String)
    case cognitiveTaskDetails(UUID, UUID, CaptureDevice, CognitiveTaskKind, Bool, String)
    case goNoGoDifficulty(UUID, UUID, CaptureDevice, Bool, String)
    case goNoGo(UUID, UUID, CaptureDevice, Bool, String, GoNoGoDifficulty)
    case nBackLevel(UUID, UUID, CaptureDevice, Bool, String)
    case nBack(UUID, UUID, CaptureDevice, Bool, String, NBackLevel)
    case memoryLevel(UUID, UUID, CaptureDevice, Bool, String)
    case memory(UUID, UUID, CaptureDevice, Bool, String, MemoryLevel)
    case trailsLevel(UUID, UUID, CaptureDevice, Bool, String)
    case trails(UUID, UUID, CaptureDevice, Bool, String, TrailMakingLevel)
    case debugCognitiveTasks(UUID, UUID)
    case debugGoNoGoDifficulty(UUID, UUID)
    case debugGoNoGo(UUID, UUID, GoNoGoDifficulty)
    case debugNBackLevel(UUID, UUID)
    case debugNBack(UUID, UUID, NBackLevel)
    case debugMemoryLevel(UUID, UUID)
    case debugMemory(UUID, UUID, MemoryLevel)
    case debugTrailsLevel(UUID, UUID)
    case debugTrails(UUID, UUID, TrailMakingLevel)
    case quickSession(UUID, UUID, CaptureDevice, Bool, String)
    case summary(UUID, UUID)
    case recordingReview(UUID, UUID)
    case liveBrainView(UUID, UUID?, Date?, CaptureDevice)
    case trendReview(UUID, UUID)
    case profile(UUID)
    case placeholder(String)

    var profileID: UUID? {
        switch self {
        case .profiles, .review, .placeholder: nil
        case .devices(let id), .profile(let id),
             .quality(let id, _), .sessionSelection(let id, _, _, _),
             .sessionMode(let id, _, _, _, _), .cognitiveTasks(let id, _, _, _, _),
             .cognitiveTaskDetails(let id, _, _, _, _, _),
             .goNoGoDifficulty(let id, _, _, _, _), .goNoGo(let id, _, _, _, _, _),
             .nBackLevel(let id, _, _, _, _), .nBack(let id, _, _, _, _, _),
             .memoryLevel(let id, _, _, _, _), .memory(let id, _, _, _, _, _),
             .trailsLevel(let id, _, _, _, _), .trails(let id, _, _, _, _, _),
             .debugCognitiveTasks(let id, _), .debugGoNoGoDifficulty(let id, _),
             .debugGoNoGo(let id, _, _), .debugNBackLevel(let id, _),
             .debugNBack(let id, _, _), .debugMemoryLevel(let id, _),
             .debugMemory(let id, _, _), .debugTrailsLevel(let id, _),
             .debugTrails(let id, _, _), .quickSession(let id, _, _, _, _),
             .summary(let id, _), .recordingReview(let id, _),
             .liveBrainView(let id, _, _, _), .trendReview(let id, _): id
        }
    }
}

struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ParticipantProfile.name) private var profiles: [ParticipantProfile]
    @Query(sort: \ParticipantSession.startedAt) private var participantSessions: [ParticipantSession]
    @Query(sort: \RecordingSession.startedAt) private var recordings: [RecordingSession]
    @AppStorage("fNIIRSRecordIR.selectedProfileID") private var selectedProfileIDString = ""
    @State private var path: [AppRoute] = []
    @State private var sessionErrorMessage: String?

    private var selectedProfile: ParticipantProfile? {
        guard let id = UUID(uuidString: selectedProfileIDString) else { return nil }
        return profile(withID: id)
    }

    private var badgeCatalog: [UUID: [ProfileBadge]] {
        Dictionary(uniqueKeysWithValues: profiles.map { profile in
            (profile.id, ProfileBadgeSummary(profileID: profile.id, recordings: recordings).featured)
        })
    }

    var body: some View {
        NavigationStack(path: $path) {
            WelcomeScreen(
                selectedProfile: selectedProfile,
                collect: {
                    if let selectedProfile {
                        path.append(.devices(selectedProfile.id))
                    } else {
                        path.append(.profiles)
                    }
                },
                review: { path.append(.review) },
                changeProfile: { path.append(.profiles) }
            )
            .navigationDestination(for: AppRoute.self) { route in
                Group {
                switch route {
                case .profiles:
                    ProfilePickerScreen { profile in
                        setSelectedProfile(profile)
                        path.append(.devices(profile.id))
                    }
                case .review:
                    FullReviewDashboardScreen(
                        profileID: selectedProfile?.id,
                        openProfile: { profileID in path.append(.profile(profileID)) },
                        collectData: { profileID in
                            guard let profileID else {
                                path.append(.profiles)
                                return
                            }
                            path.append(.devices(profileID))
                        },
                        openRecording: { profileID, recordingID in path.append(.recordingReview(profileID, recordingID)) },
                        returnWelcome: { path.removeAll() },
                        onProfileChange: { profileID in
                            selectedProfileIDString = profileID.uuidString
                        }
                    )
                case .devices(let profileID):
                    if let profile = profile(withID: profileID) {
                        DeviceSelectionScreen(
                            profile: profile,
                            onContinue: { device in path.append(.quality(profileID, device)) },
                            onCognitiveTasksWithoutDevice: { selectedProfile in
                                startHardwareFreeTasks(profileID: selectedProfile.id)
                            }
                        )
                    } else {
                        missingProfile
                    }
                case .quality(let profileID, let device):
                    if let profile = profile(withID: profileID) {
                        SignalQualityScreen(profile: profile, device: device) { passed, warning in
                            selectOrCreateSession(
                                profileID: profileID,
                                device: device,
                                qualityPassed: passed,
                                qualityWarning: warning
                            )
                        }
                    } else {
                        missingProfile
                    }
                case .sessionSelection(let profileID, let device, let passed, let warning):
                    if profile(withID: profileID) != nil {
                        SessionSelectionScreen(profileID: profileID) { sessionID in
                            path.append(.sessionMode(profileID, sessionID, device, passed, warning))
                        }
                    } else {
                        missingProfile
                    }
                case .sessionMode(let profileID, let participantSessionID, let device, let passed, let warning):
                    if let profile = profile(withID: profileID) {
                        SessionModeScreen(
                            profile: profile,
                            sessionID: participantSessionID,
                            device: device,
                            onQuickSession: {
                                path.append(.quickSession(profileID, participantSessionID, device, passed, warning))
                            },
                            onLiveBrainView: {
                                path.append(.liveBrainView(profileID, participantSessionID, nil, device))
                            },
                            onFullCognitiveTraining: {
                                path.append(.cognitiveTasks(profileID, participantSessionID, device, passed, warning))
                            }
                        )
                    } else {
                        missingProfile
                    }
                case .cognitiveTasks(let profileID, let participantSessionID, let device, let passed, let warning):
                    if let profile = profile(withID: profileID) {
                        CognitiveTaskSelectionScreen(
                            profileName: profile.name,
                            device: device
                        ) { task in
                            if task == .goNoGo {
                                path.append(.goNoGoDifficulty(
                                    profileID,
                                    participantSessionID,
                                    device,
                                    passed,
                                    warning
                                ))
                            } else if task == .nBack {
                                path.append(.nBackLevel(
                                    profileID,
                                    participantSessionID,
                                    device,
                                    passed,
                                    warning
                                ))
                            } else if task == .memory {
                                path.append(.memoryLevel(
                                    profileID,
                                    participantSessionID,
                                    device,
                                    passed,
                                    warning
                                ))
                            } else if task == .trailMaking {
                                path.append(.trailsLevel(
                                    profileID,
                                    participantSessionID,
                                    device,
                                    passed,
                                    warning
                                ))
                            } else {
                                path.append(.cognitiveTaskDetails(
                                    profileID,
                                    participantSessionID,
                                    device,
                                    task,
                                    passed,
                                    warning
                                ))
                            }
                        }
                    } else {
                        missingProfile
                    }
                case .goNoGoDifficulty(let profileID, let participantSessionID, let device, let passed, let warning):
                    if let profile = profile(withID: profileID) {
                        GoNoGoDifficultySelectionScreen(
                            profileName: profile.name,
                            device: device
                        ) { difficulty in
                            path.append(.goNoGo(
                                profileID,
                                participantSessionID,
                                device,
                                passed,
                                warning,
                                difficulty
                            ))
                        }
                    } else {
                        missingProfile
                    }
                case .goNoGo(let profileID, let participantSessionID, let device, let passed, let warning, let difficulty):
                    if let profile = profile(withID: profileID) {
                        GoNoGoTaskScreen(
                            profileID: profileID,
                            participantSessionID: participantSessionID,
                            profileName: profile.name,
                            device: device,
                            qualityPassed: passed,
                            qualityWarning: warning,
                            isDebugMode: false,
                            difficulty: difficulty,
                            runAnotherScan: { returnToSessionMode(profileID: profileID, sessionID: participantSessionID) },
                            returnWelcome: { path.removeAll() }
                        )
                    } else {
                        missingProfile
                    }
                case .nBackLevel(let profileID, let participantSessionID, let device, let passed, let warning):
                    if let profile = profile(withID: profileID) {
                        NBackLevelSelectionScreen(profileName: profile.name, device: device) { level in
                            path.append(.nBack(
                                profileID,
                                participantSessionID,
                                device,
                                passed,
                                warning,
                                level
                            ))
                        }
                    } else {
                        missingProfile
                    }
                case .nBack(let profileID, let participantSessionID, let device, let passed, let warning, let level):
                    if let profile = profile(withID: profileID) {
                        NBackTaskScreen(
                            profileID: profileID,
                            participantSessionID: participantSessionID,
                            profileName: profile.name,
                            device: device,
                            qualityPassed: passed,
                            qualityWarning: warning,
                            isDebugMode: false,
                            level: level,
                            runAnotherScan: { returnToSessionMode(profileID: profileID, sessionID: participantSessionID) },
                            returnWelcome: { path.removeAll() }
                        )
                    } else {
                        missingProfile
                    }
                case .memoryLevel(let profileID, let participantSessionID, let device, let passed, let warning):
                    if let profile = profile(withID: profileID) {
                        MemoryLevelSelectionScreen(profileName: profile.name, device: device) { level in
                            path.append(.memory(
                                profileID,
                                participantSessionID,
                                device,
                                passed,
                                warning,
                                level
                            ))
                        }
                    } else {
                        missingProfile
                    }
                case .memory(let profileID, let participantSessionID, let device, let passed, let warning, let level):
                    if let profile = profile(withID: profileID) {
                        MemoryTaskScreen(
                            profileID: profileID,
                            participantSessionID: participantSessionID,
                            profileName: profile.name,
                            device: device,
                            qualityPassed: passed,
                            qualityWarning: warning,
                            isDebugMode: false,
                            level: level,
                            runAnotherScan: { returnToSessionMode(profileID: profileID, sessionID: participantSessionID) },
                            returnWelcome: { path.removeAll() }
                        )
                    } else {
                        missingProfile
                    }
                case .trailsLevel(let profileID, let participantSessionID, let device, let passed, let warning):
                    if let profile = profile(withID: profileID) {
                        TrailMakingLevelSelectionScreen(profileName: profile.name, device: device) { level in
                            path.append(.trails(
                                profileID,
                                participantSessionID,
                                device,
                                passed,
                                warning,
                                level
                            ))
                        }
                    } else {
                        missingProfile
                    }
                case .trails(let profileID, let participantSessionID, let device, let passed, let warning, let level):
                    if let profile = profile(withID: profileID) {
                        TrailMakingTaskScreen(
                            profileID: profileID,
                            participantSessionID: participantSessionID,
                            profileName: profile.name,
                            device: device,
                            qualityPassed: passed,
                            qualityWarning: warning,
                            isDebugMode: false,
                            level: level,
                            runAnotherScan: { returnToSessionMode(profileID: profileID, sessionID: participantSessionID) },
                            returnWelcome: { path.removeAll() }
                        )
                    } else {
                        missingProfile
                    }
                case .debugCognitiveTasks(let profileID, let participantSessionID):
                    if let profile = profile(withID: profileID) {
                    CognitiveTaskSelectionScreen(
                        profileName: profile.name,
                        device: nil,
                        isDebugMode: true
                    ) { task in
                        if task == .goNoGo {
                            path.append(.debugGoNoGoDifficulty(profileID, participantSessionID))
                        } else if task == .nBack {
                            path.append(.debugNBackLevel(profileID, participantSessionID))
                        } else if task == .memory {
                            path.append(.debugMemoryLevel(profileID, participantSessionID))
                        } else if task == .trailMaking {
                            path.append(.debugTrailsLevel(profileID, participantSessionID))
                        }
                    }
                    } else {
                        missingProfile
                    }
                case .debugGoNoGoDifficulty(let profileID, let participantSessionID):
                    if let profile = profile(withID: profileID) {
                    GoNoGoDifficultySelectionScreen(
                        profileName: profile.name,
                        device: nil,
                        isDebugMode: true
                    ) { difficulty in
                        path.append(.debugGoNoGo(profileID, participantSessionID, difficulty))
                    }
                    } else {
                        missingProfile
                    }
                case .debugGoNoGo(let profileID, let participantSessionID, let difficulty):
                    if let profile = profile(withID: profileID) {
                    GoNoGoTaskScreen(
                        profileID: profileID,
                        participantSessionID: participantSessionID,
                        profileName: profile.name,
                        device: nil,
                        qualityPassed: true,
                        qualityWarning: "",
                        isDebugMode: true,
                        difficulty: difficulty
                    )
                    } else {
                        missingProfile
                    }
                case .debugNBackLevel(let profileID, let participantSessionID):
                    if let profile = profile(withID: profileID) {
                    NBackLevelSelectionScreen(
                        profileName: profile.name,
                        device: nil,
                        isDebugMode: true
                    ) { level in
                        path.append(.debugNBack(profileID, participantSessionID, level))
                    }
                    } else {
                        missingProfile
                    }
                case .debugNBack(let profileID, let participantSessionID, let level):
                    if let profile = profile(withID: profileID) {
                    NBackTaskScreen(
                        profileID: profileID,
                        participantSessionID: participantSessionID,
                        profileName: profile.name,
                        device: nil,
                        qualityPassed: true,
                        qualityWarning: "",
                        isDebugMode: true,
                        level: level
                    )
                    } else {
                        missingProfile
                    }
                case .debugMemoryLevel(let profileID, let participantSessionID):
                    if let profile = profile(withID: profileID) {
                    MemoryLevelSelectionScreen(
                        profileName: profile.name,
                        device: nil,
                        isDebugMode: true
                    ) { level in
                        path.append(.debugMemory(profileID, participantSessionID, level))
                    }
                    } else {
                        missingProfile
                    }
                case .debugMemory(let profileID, let participantSessionID, let level):
                    if let profile = profile(withID: profileID) {
                    MemoryTaskScreen(
                        profileID: profileID,
                        participantSessionID: participantSessionID,
                        profileName: profile.name,
                        device: nil,
                        qualityPassed: true,
                        qualityWarning: "",
                        isDebugMode: true,
                        level: level
                    )
                    } else {
                        missingProfile
                    }
                case .debugTrailsLevel(let profileID, let participantSessionID):
                    if let profile = profile(withID: profileID) {
                    TrailMakingLevelSelectionScreen(
                        profileName: profile.name,
                        device: nil,
                        isDebugMode: true
                    ) { level in
                        path.append(.debugTrails(profileID, participantSessionID, level))
                    }
                    } else {
                        missingProfile
                    }
                case .debugTrails(let profileID, let participantSessionID, let level):
                    if let profile = profile(withID: profileID) {
                    TrailMakingTaskScreen(
                        profileID: profileID,
                        participantSessionID: participantSessionID,
                        profileName: profile.name,
                        device: nil,
                        qualityPassed: true,
                        qualityWarning: "",
                        isDebugMode: true,
                        level: level
                    )
                    } else {
                        missingProfile
                    }
                case .cognitiveTaskDetails(let profileID, _, let device, let task, _, _):
                    if let profile = profile(withID: profileID) {
                        CognitiveTaskDetailsScreen(
                            task: task,
                            profileName: profile.name,
                            device: device
                        )
                    } else {
                        missingProfile
                    }
                case .quickSession(let profileID, let participantSessionID, let device, let passed, let warning):
                    if let profile = profile(withID: profileID) {
                        QuickSessionScreen(
                            profileID: profileID,
                            participantSessionID: participantSessionID,
                            profileName: profile.name,
                            device: device,
                            qualityPassed: passed,
                            qualityWarning: warning
                        ) { sessionID in
                            path.append(.summary(profileID, sessionID))
                        }
                    } else {
                        missingProfile
                    }
                case .summary(let profileID, let sessionID), .recordingReview(let profileID, let sessionID):
                    if let profile = profile(withID: profileID) {
                        let isReview = if case .recordingReview = route { true } else { false }
                        SessionSummaryScreen(
                            profile: profile,
                            sessionID: sessionID,
                            openLiveBrainView: { participantSessionID, sessionDay, device in
                                path.append(.liveBrainView(profileID, participantSessionID, sessionDay, device))
                            },
                            openTrendReview: { participantSessionID in
                                path.append(.trendReview(profileID, participantSessionID))
                            },
                            openProfile: {
                                path.append(.profile(profileID))
                            },
                            runAnotherQuickScan: { session in
                                guard let participantSessionID = session.participantSessionID else { return }
                                path.append(.quickSession(
                                    profileID,
                                    participantSessionID,
                                    session.device,
                                    session.qualityPassed,
                                    session.qualityWarning
                                ))
                            },
                            runAnotherScan: { recording in
                                if path.contains(where: {
                                    if case .sessionMode(let id, _, _, _, _) = $0 { return id == profileID }
                                    return false
                                }) {
                                    returnToSessionMode(profileID: profileID)
                                } else {
                                    selectOrCreateSession(
                                        profileID: profileID, device: recording.device,
                                        qualityPassed: false, qualityWarning: "Check device contact before starting another recording."
                                    )
                                }
                            },
                            returnHome: { path.removeAll() },
                            closeReview: isReview ? { if !path.isEmpty { path.removeLast() } } : nil
                        )
                    } else {
                        missingProfile
                    }
                case .liveBrainView(let profileID, let participantSessionID, let sessionDay, let device):
                    if let profile = profile(withID: profileID) {
                        let context = liveQualityContext(profileID: profileID, device: device)
                        LiveBrainView(
                            profileID: profileID,
                            profileName: profile.name,
                            participantSessionID: participantSessionID,
                            sessionDay: sessionDay,
                            device: device,
                            returnWelcome: { path.removeAll() },
                            runAnotherScan: {
                                if path.contains(where: {
                                    if case .sessionMode(let id, _, _, _, _) = $0 { return id == profileID }
                                    return false
                                }) {
                                    returnToSessionMode(profileID: profileID, sessionID: participantSessionID)
                                } else {
                                    selectOrCreateSession(
                                        profileID: profileID, device: device,
                                        qualityPassed: context.passed, qualityWarning: context.warning
                                    )
                                }
                            },
                            openTrends: { path.append(.review) },
                            openProfile: { path.append(.profile(profileID)) },
                            qualityPassed: context.passed,
                            qualityWarning: context.warning
                        )
                    } else {
                        missingProfile
                    }
                case .trendReview(let profileID, let sessionID):
                    if let profile = profile(withID: profileID) {
                        FullReviewDashboardScreen(
                            profileID: profile.id,
                            sessionID: sessionID,
                            openProfile: { path.append(.profile($0)) },
                            collectData: { selectedProfileID in
                                path.append(selectedProfileID.map { .devices($0) } ?? .profiles)
                            },
                            openRecording: { profileID, recordingID in path.append(.recordingReview(profileID, recordingID)) },
                            returnWelcome: { path.removeAll() },
                            onProfileChange: { selectedProfileID in
                                selectedProfileIDString = selectedProfileID.uuidString
                            }
                        )
                    } else {
                        missingProfile
                    }
                case .profile(let profileID):
                    if let profile = profile(withID: profileID) {
                        ProfileDetailScreen(profile: profile) {
                            if selectedProfileIDString == profileID.uuidString {
                                selectedProfileIDString = ""
                            }
                            path.removeAll()
                        }
                    } else {
                        missingProfile
                    }
                case .placeholder(let title):
                    FeaturePlaceholderScreen(title: title)
                }
                }
                .environment(\.badgeProfileID, route.profileID)
            }
        }
        .environment(\.profileBadgeCatalog, badgeCatalog)
        .onChange(of: profiles.map(\.id)) { _, profileIDs in
            guard let selectedID = UUID(uuidString: selectedProfileIDString),
                  !profileIDs.contains(selectedID)
            else {
                return
            }
            selectedProfileIDString = ""
        }
        .tint(AppPalette.cyan)
        .preferredColorScheme(.dark)
        .alert("Session setup", isPresented: Binding(
            get: { sessionErrorMessage != nil },
            set: { if !$0 { sessionErrorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { sessionErrorMessage = nil }
        } message: {
            Text(sessionErrorMessage ?? "The session could not be prepared.")
        }
    }

    private var missingProfile: some View {
        ContentUnavailableView(
            "Profile unavailable",
            systemImage: "person.crop.circle.badge.questionmark",
            description: Text("Return to the welcome screen and choose a profile.")
        )
    }

    private func profile(withID id: UUID) -> ParticipantProfile? {
        profiles.first { $0.id == id }
    }

    private func setSelectedProfile(_ profile: ParticipantProfile) {
        selectedProfileIDString = profile.id.uuidString
    }

    private func liveQualityContext(profileID: UUID, device: CaptureDevice) -> (passed: Bool, warning: String) {
        for route in path.reversed() {
            if case .sessionMode(let id, _, let selectedDevice, let passed, let warning) = route,
               id == profileID, selectedDevice == device {
                return (passed, warning)
            }
        }
        return (false, "Live view was opened from review without a new contact check.")
    }

    private func returnToSessionMode(profileID: UUID, sessionID: UUID? = nil) {
        guard let destinationIndex = path.lastIndex(where: { route in
            guard case .sessionMode(let routeProfileID, let routeSessionID, _, _, _) = route else {
                return false
            }
            return routeProfileID == profileID && (sessionID == nil || routeSessionID == sessionID)
        }) else {
            return
        }
        path = Array(path[...destinationIndex])
    }

    private func hasSessionModeRoute(profileID: UUID, sessionID: UUID) -> Bool {
        path.contains { route in
            guard case .sessionMode(let routeProfileID, let routeSessionID, _, _, _) = route else {
                return false
            }
            return routeProfileID == profileID && routeSessionID == sessionID
        }
    }

    private func startHardwareFreeTasks(profileID: UUID) {
        let today = participantSessions
            .filter {
                $0.profileID == profileID && Calendar.current.isDateInToday($0.startedAt)
            }
            .sorted { $0.startedAt < $1.startedAt }
        if let session = today.first {
            path.append(.debugCognitiveTasks(profileID, session.id))
            return
        }

        let session = ParticipantSession(profileID: profileID)
        modelContext.insert(session)
        do {
            try modelContext.save()
            path.append(.debugCognitiveTasks(profileID, session.id))
        } catch {
            modelContext.rollback()
            sessionErrorMessage = "The profile session could not be saved: \(error.localizedDescription)"
        }
    }

    private func selectOrCreateSession(
        profileID: UUID,
        device: CaptureDevice,
        qualityPassed: Bool,
        qualityWarning: String
    ) {
        let today = Date.now
        let todaysSessions = participantSessions.filter {
            $0.profileID == profileID && Calendar.current.isDate($0.startedAt, inSameDayAs: today)
        }
        if !todaysSessions.isEmpty {
            path.append(.sessionSelection(profileID, device, qualityPassed, qualityWarning))
            return
        }

        let legacyScans = recordings.filter {
            $0.profileID == profileID
                && $0.participantSessionID == nil
                && Calendar.current.isDate($0.startedAt, inSameDayAs: today)
        }
        let createdAt = legacyScans.map(\.startedAt).min() ?? today
        let participantSession = ParticipantSession(profileID: profileID, startedAt: createdAt)
        modelContext.insert(participantSession)
        for scan in legacyScans {
            scan.participantSessionID = participantSession.id
        }
        do {
            try modelContext.save()
            if legacyScans.isEmpty {
                path.append(.sessionMode(profileID, participantSession.id, device, qualityPassed, qualityWarning))
            } else {
                path.append(.sessionSelection(profileID, device, qualityPassed, qualityWarning))
            }
        } catch {
            modelContext.rollback()
            sessionErrorMessage = "The session could not be saved: \(error.localizedDescription)"
        }
    }
}

private struct WelcomeScreen: View {
    let selectedProfile: ParticipantProfile?
    let collect: () -> Void
    let review: () -> Void
    let changeProfile: () -> Void

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 20) {
                    AppHeader()
                    VStack(spacing: 5) {
                        Text("A clearer picture of your brain health")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 24)

                    if let selectedProfile {
                        HStack(spacing: 12) {
                            ProfileNameLabel(name: selectedProfile.name, profileID: selectedProfile.id)
                                .font(.headline)
                            Spacer()
                            Button("Change profile", action: changeProfile)
                                .font(.subheadline.weight(.semibold))
                        }
                        .padding()
                        .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 14))
                    }

                    Image("BrainUnderLay")
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 24))
                        .accessibilityLabel("A person using a phone while wearing a headband")

                    Button(action: collect) {
                        Label("Collect Data", systemImage: "waveform.path.ecg")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding()
                    }
                    .buttonStyle(PrimaryActionStyle())

                    Button(action: review) {
                        Label("Review Data", systemImage: "chart.xyaxis.line")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding()
                    }
                    .buttonStyle(SecondaryActionStyle())


                    Text("Your profiles and recording summaries are stored on this device.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 8)

                    Text("This statement has not been evaluated by the Food and Drug Administration. This product is not intended to diagnose, treat, cure, or prevent any disease.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 2)
                }
                .padding(22)
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
    }
}

private struct ProfilePickerScreen: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \ParticipantProfile.name) private var profiles: [ParticipantProfile]
    @State private var showingCreateProfile = false
    let onSelect: (ParticipantProfile) -> Void

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Image(systemName: "person.2.circle.fill")
                        .font(.system(size: 76))
                        .foregroundStyle(AppPalette.cyan)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                        .background(AppPalette.card, in: RoundedRectangle(cornerRadius: 20))
                        .accessibilityLabel("Profiles")
                    Text("Choose a profile")
                        .font(.title.bold())
                    Text("Select an existing profile or create one to begin a session.")
                        .foregroundStyle(.secondary)

                    Button {
                        showingCreateProfile = true
                    } label: {
                        Label("Create new profile", systemImage: "person.badge.plus")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                    .buttonStyle(SecondaryActionStyle())

                    if profiles.isEmpty {
                        ContentUnavailableView(
                            "No profiles yet",
                            systemImage: "person.crop.circle",
                            description: Text("Create a profile to save sessions on this device.")
                        )
                        .padding(.top, 20)
                    } else {
                        ForEach(profiles) { profile in
                            Button {
                                onSelect(profile)
                            } label: {
                                HStack(spacing: 14) {
                                    Image(systemName: "person.crop.circle.fill")
                                        .font(.title2)
                                        .foregroundStyle(AppPalette.cyan)
                                    VStack(alignment: .leading) {
                                        ProfileNameLabel(name: profile.name, profileID: profile.id).font(.headline)
                                        Text("Created \(profile.createdAt.formatted(date: .abbreviated, time: .omitted))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .foregroundStyle(.secondary)
                                }
                                .padding()
                                .background(AppPalette.card)
                                .clipShape(RoundedRectangle(cornerRadius: 16))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding()
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Profiles")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingCreateProfile) {
            CreateProfileSheet(onCreate: onSelect)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
    }
}

private struct CreateProfileSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @State private var name = ""
    @State private var errorMessage: String?
    let onCreate: (ParticipantProfile) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("Profile") {
                    TextField("Name", text: $name)
                        .textInputAutocapitalization(.words)
                        .autocorrectionDisabled()
                }
                if let errorMessage {
                    Text(errorMessage)
                        .foregroundStyle(.red)
                }
            }
            .navigationTitle("New profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { createProfile() }
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func createProfile() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }
        let profile = ParticipantProfile(name: trimmedName)
        modelContext.insert(profile)
        do {
            try modelContext.save()
            dismiss()
            onCreate(profile)
        } catch {
            modelContext.delete(profile)
            errorMessage = "The profile could not be saved: \(error.localizedDescription)"
        }
    }
}

private struct ProfileDetailScreen: View {
    let profile: ParticipantProfile
    let onDeleted: () -> Void

    @Environment(\.modelContext) private var modelContext
    @Query(sort: \RecordingSession.startedAt) private var sessions: [RecordingSession]
    @Query(sort: \ParticipantSession.startedAt) private var participantSessions: [ParticipantSession]
    @State private var editedName = ""
    @State private var showingDeleteConfirmation = false
    @State private var showingFileConfirmation = false
    @State private var showingError = false
    @State private var errorMessage = ""
    @StateObject private var localTransfer = LocalProfileTransfer()
    @State private var showingLocalTransfer = false

    private var profileSessions: [RecordingSession] {
        sessions.filter { $0.profileID == profile.id }
    }

    private var recordingSummary: ProfileRecordingSummary {
        ProfileRecordingSummary(recordings: profileSessions)
    }

    private var sessionDurationTotals: [Double] {
        let groups = Dictionary(grouping: profileSessions) { session in
            if let participantSessionID = session.participantSessionID {
                "session:\(participantSessionID.uuidString)"
            } else {
                "day:\(Calendar.current.startOfDay(for: session.startedAt).timeIntervalSince1970)"
            }
        }
        return groups.values.map { scans in
            scans.reduce(0) { $0 + $1.durationSeconds }
        }
    }

    private var averageDuration: Double {
        guard !sessionDurationTotals.isEmpty else { return 0 }
        return sessionDurationTotals.reduce(0, +) / Double(sessionDurationTotals.count)
    }

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            Form {
                Section("Profile") {
                    HStack {
                        TextField("Name", text: $editedName)
                            .textInputAutocapitalization(.words)
                            .autocorrectionDisabled()
                        ProfileBadgeIcons(profileID: profile.id)
                    }
                    streakSummary
                    LabeledContent("Created") {
                        Text(profile.createdAt.formatted(date: .long, time: .shortened))
                            .foregroundStyle(.secondary)
                    }
                    Button("Save name", action: saveName)
                        .disabled(
                            editedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                            editedName.trimmingCharacters(in: .whitespacesAndNewlines) == profile.name
                        )
                }

                Section("Sessions") {
                    LabeledContent("Number of sessions", value: "\(sessionDurationTotals.count)")
                    LabeledContent("Average session duration", value: formattedDuration(averageDuration))
                }

                Section("Recording Totals") {
                    LabeledContent("Total scans", value: "\(recordingSummary.totalScans)")
                    LabeledContent("Total recording time", value: ProfileRecordingSummary.formattedDuration(recordingSummary.totalSeconds))
                    LabeledContent("Days with at least one scan", value: "\(recordingSummary.activeDays)")
                }

                Section("Your Earned Badges") {
                    ProfileBadgeCollection(summary: ProfileBadgeSummary(
                        profileID: profile.id, recordings: profileSessions
                    ))
                }

                Section {
                    LabeledContent(
                        recordingSummary.estimatedLiveScans > 0 ? "Live recordings (estimated)" : "Live recordings",
                        value: "\(recordingSummary.liveScans)"
                    )
                    LabeledContent(
                        recordingSummary.estimatedQuickScans > 0 ? "2-minute scans (estimated)" : "2-minute scans",
                        value: "\(recordingSummary.quickScans)"
                    )
                    LabeledContent("Cognitive tests with device", value: "\(recordingSummary.cognitiveWithDevice)")
                    LabeledContent("Cognitive tests without device", value: "\(recordingSummary.cognitiveWithoutDevice)")
                    if recordingSummary.unclassifiedScans > 0 {
                        LabeledContent("Type unavailable", value: "\(recordingSummary.unclassifiedScans)")
                    }
                } header: {
                    Text("Scan Types")
                } footer: {
                    if recordingSummary.estimatedLiveScans + recordingSummary.estimatedQuickScans > 0 {
                        Text("Older scans have no saved type. Non-cognitive scans lasting 115–125 seconds are estimated as 2-minute scans; other durations as live recordings. New scans have an explicit type.")
                    }
                }

                Section {
                    Button {
                        showingLocalTransfer = true
                    } label: {
                        Label("Transfer Data to Local Computer", systemImage: "wifi")
                    }
                    .disabled(!localTransfer.wifiAvailable)
                } footer: {
                    Text(localTransfer.wifiAvailable
                         ? "Download only this profile's data from a computer on the same trusted private Wi-Fi. No cloud server or computer app is needed."
                         : "Only works when connected to a local Wi-Fi network. Connect the iPhone to your home Wi-Fi to enable transfer.")
                }

                Section {
                    Button("Delete profile", role: .destructive) {
                        showingDeleteConfirmation = true
                    }
                } footer: {
                    Text("You’ll be asked whether to also delete this profile’s saved recording files.")
                }
            }
            .scrollContentBackground(.hidden)
        }
        .navigationTitle("Profile")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { editedName = profile.name }
        .sheet(isPresented: $showingLocalTransfer) {
            ProfileTransferView(
                profile: profile, recordings: profileSessions, sessions: participantSessions,
                transfer: localTransfer
            )
        }
        .confirmationDialog(
            "Delete \(profile.name)?",
            isPresented: $showingDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Continue to file options", role: .destructive) {
                showingFileConfirmation = true
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the profile and its saved session records.")
        }
        .confirmationDialog(
            "Delete this profile’s recording files too?",
            isPresented: $showingFileConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete profile and files", role: .destructive) {
                deleteProfile(deleteFiles: true)
            }
            Button("Delete profile, keep files") {
                deleteProfile(deleteFiles: false)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Recording files are stored in this app’s Documents folder.")
        }
        .alert("Profile update", isPresented: $showingError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage)
        }
    }

    private var streakSummary: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Current Daily Streak").font(.headline)
            Label(
                "\(recordingSummary.streakDays)-day streak",
                systemImage: recordingSummary.streakDays > 0 ? "flame.fill" : "calendar"
            )
            .font(.title2.bold())
            .foregroundStyle(recordingSummary.streakDays > 0 ? .orange : AppPalette.cyan)
            Text(recordingSummary.streakMessage).font(.subheadline)
            if recordingSummary.streakDays > 0 {
                Text(recordingSummary.recordedToday ? "Includes today's recording." : "Consecutive days through yesterday.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("Any saved recording counts, including cognitive tasks without a device.")
                .font(.caption2).foregroundStyle(.secondary)
        }.padding(.vertical, 8)
    }

    private func saveName() {
        let newName = editedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty else { return }
        let oldName = profile.name
        profile.name = newName
        do {
            try modelContext.save()
        } catch {
            profile.name = oldName
            editedName = oldName
            errorMessage = "The profile name could not be saved: \(error.localizedDescription)"
            showingError = true
        }
    }

    private func deleteProfile(deleteFiles: Bool) {
        do {
            if deleteFiles {
                let documents = try FileManager.default.url(
                    for: .documentDirectory,
                    in: .userDomainMask,
                    appropriateFor: nil,
                    create: false
                )
                let profileDirectory = documents
                    .appendingPathComponent("fNIIRSRecordings", isDirectory: true)
                    .appendingPathComponent(profile.id.uuidString, isDirectory: true)
                if FileManager.default.fileExists(atPath: profileDirectory.path) {
                    try FileManager.default.removeItem(at: profileDirectory)
                }
            }

            for session in profileSessions {
                modelContext.delete(session)
            }
            for session in participantSessions where session.profileID == profile.id {
                modelContext.delete(session)
            }
            modelContext.delete(profile)
            try modelContext.save()
            onDeleted()
        } catch {
            modelContext.rollback()
            errorMessage = "The profile could not be deleted completely: \(error.localizedDescription)"
            showingError = true
        }
    }

    private func formattedDuration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "—" }
        let totalSeconds = Int(seconds.rounded())
        let minutes = totalSeconds / 60
        let remainingSeconds = totalSeconds % 60
        return minutes > 0
            ? "\(minutes) min \(remainingSeconds) sec"
            : "\(remainingSeconds) sec"
    }
}

struct FeaturePlaceholderScreen: View {
    let title: String

    var body: some View {
        ZStack {
            AppPalette.background.ignoresSafeArea()
            ContentUnavailableView(
                "\(title) is coming later",
                systemImage: "sparkles",
                description: Text("This area is reserved for a future app view.")
            )
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct PostScanNavigationActions: View {
    let runAnotherScan: (() -> Void)?
    let returnWelcome: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            if let runAnotherScan {
                Button(action: runAnotherScan) {
                    Label("Run another scan", systemImage: "arrow.clockwise")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding()
                }
                .buttonStyle(PrimaryActionStyle())
            }
            Button("Return to Welcome Screen", action: returnWelcome)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AppPalette.cyan)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
        }
    }
}

enum AppPalette {
    static let background = Color(red: 0.025, green: 0.035, blue: 0.075)
    static let card = Color(red: 0.075, green: 0.09, blue: 0.15)
    static let cyan = Color(red: 0.12, green: 0.78, blue: 0.98)
    static let green = Color(red: 0.31, green: 0.91, blue: 0.52)
    static let warning = Color(red: 1.0, green: 0.68, blue: 0.22)
}

struct PrimaryActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(AppPalette.background)
            .background(AppPalette.cyan.opacity(configuration.isPressed ? 0.7 : 1))
            .clipShape(RoundedRectangle(cornerRadius: 16))
    }
}

struct SecondaryActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white)
            .background(AppPalette.card.opacity(configuration.isPressed ? 0.7 : 1))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(AppPalette.cyan.opacity(0.35)))
            .clipShape(RoundedRectangle(cornerRadius: 16))
    }
}
