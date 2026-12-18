import Foundation
import SwiftData
import MuseKit
import MendiSereniBrainKit

/// A selectable capture configuration, including hardware backend and requested modalities.
///
/// Keep the modality flags and backend mapping in sync: capture, quality checks, and
/// post-session analysis use these properties to decide which streams to require.
enum CaptureDevice: String, CaseIterable, Identifiable, Codable {
    case mendiNIRS
    case mendiEEG
    case mendiSereniBrain
    case muse
    case museFNIRS
    case museEEG
    case museFNIRSEEG
    case cognitiveOnly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .mendiNIRS: "Brain Recorder (NIRS ONLY)"
        case .mendiEEG: "Brain Recorder (EEG ONLY)"
        case .mendiSereniBrain: "Brain Recorder (NIRS-EEG)"
        case .muse, .museFNIRSEEG: "MUSE fNIRS-EEG device"
        case .museFNIRS: "MUSE fNIRS device"
        case .museEEG: "MUSE EEG device"
        case .cognitiveOnly: "Cognitive tasks without device"
        }
    }

    var subtitle: String {
        switch self {
        case .mendiNIRS, .museFNIRS: "fNIRS"
        case .mendiEEG, .museEEG: "EEG"
        case .mendiSereniBrain, .muse, .museFNIRSEEG: "fNIRS + EEG"
        case .cognitiveOnly: "No device"
        }
    }

    var includesFNIRS: Bool {
        switch self {
        case .mendiNIRS, .mendiSereniBrain, .muse, .museFNIRS, .museFNIRSEEG: true
        case .mendiEEG, .museEEG, .cognitiveOnly: false
        }
    }

    var includesEEG: Bool {
        switch self {
        case .mendiEEG, .mendiSereniBrain, .muse, .museEEG, .museFNIRSEEG: true
        case .mendiNIRS, .museFNIRS, .cognitiveOnly: false
        }
    }

    var usesMuseKit: Bool {
        switch self {
        case .muse, .museFNIRS, .museEEG, .museFNIRSEEG: true
        case .mendiNIRS, .mendiEEG, .mendiSereniBrain, .cognitiveOnly: false
        }
    }
}

func mendiDeviceOptions(mendiDetected: Bool, sereniBrainDetected: Bool) -> [CaptureDevice] {
    switch (mendiDetected, sereniBrainDetected) {
    case (true, true): [.mendiSereniBrain]
    case (true, false): [.mendiNIRS]
    case (false, true): [.mendiEEG]
    case (false, false): []
    }
}

@MainActor
func saveCognitiveOnlySession<T: Encodable>(
    performance: T,
    taskKind: CognitiveTaskKind,
    profileID: UUID,
    participantSessionID: UUID,
    startedAt: Date,
    durationSeconds: Double,
    modelContext: ModelContext
) throws {
    let encoded = try JSONEncoder().encode(performance)
    guard let json = String(data: encoded, encoding: .utf8) else {
        throw NSError(
            domain: "fNIIRSRecordIRCognitiveTasks",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Cognitive task results could not be encoded."]
        )
    }

    let session = RecordingSession(
        profileID: profileID,
        participantSessionID: participantSessionID,
        device: .cognitiveOnly,
        startedAt: startedAt,
        durationSeconds: durationSeconds,
        qualityPassed: true,
        qualityWarning: "Cognitive task completed without a device.",
        recordingKind: .cognitive,
        cognitiveTaskJSON: taskKind == .goNoGo ? json : nil,
        nBackTaskJSON: taskKind == .nBack ? json : nil,
        memoryTaskJSON: taskKind == .memory ? json : nil,
        trailMakingTaskJSON: taskKind == .trailMaking ? json : nil
    )
    modelContext.insert(session)
    do {
        try modelContext.save()
    } catch {
        modelContext.delete(session)
        throw error
    }
}

@Model
final class ParticipantProfile {
    @Attribute(.unique) var id: UUID
    var name: String
    var createdAt: Date

    init(name: String) {
        self.id = UUID()
        self.name = name
        self.createdAt = .now
    }
}

@Model
final class ParticipantSession {
    @Attribute(.unique) var id: UUID
    var profileID: UUID
    var startedAt: Date

    init(id: UUID = UUID(), profileID: UUID, startedAt: Date = .now) {
        self.id = id
        self.profileID = profileID
        self.startedAt = startedAt
    }
}

@Model
final class RecordingSession {
    @Attribute(.unique) var id: UUID
    var profileID: UUID
    var participantSessionID: UUID?
    var deviceRawValue: String
    var startedAt: Date
    var durationSeconds: Double
    var qualityPassed: Bool
    var qualityWarning: String
    var nirsFilePath: String?
    var eegFilePath: String?
    var summaryMetricsJSON: String?
    var summaryError: String?
    var cognitiveTaskJSON: String?
    var nBackTaskJSON: String?
    var memoryTaskJSON: String?
    var trailMakingTaskJSON: String?
    var taskGLMAnalysisJSON: String?
    var taskGLMAnalysisError: String?
    var recordingKindRawValue: String?

    init(
        id: UUID = UUID(),
        profileID: UUID,
        participantSessionID: UUID? = nil,
        device: CaptureDevice,
        startedAt: Date,
        durationSeconds: Double,
        qualityPassed: Bool,
        qualityWarning: String,
        recordingKind: RecordingKind? = nil,
        nirsFilePath: String? = nil,
        eegFilePath: String? = nil,
        summaryMetricsJSON: String? = nil,
        summaryError: String? = nil,
        cognitiveTaskJSON: String? = nil,
        nBackTaskJSON: String? = nil,
        memoryTaskJSON: String? = nil,
        trailMakingTaskJSON: String? = nil,
        taskGLMAnalysisJSON: String? = nil,
        taskGLMAnalysisError: String? = nil
    ) {
        self.id = id
        self.profileID = profileID
        self.participantSessionID = participantSessionID
        self.deviceRawValue = device.rawValue
        self.startedAt = startedAt
        self.durationSeconds = durationSeconds
        self.qualityPassed = qualityPassed
        self.qualityWarning = qualityWarning
        recordingKindRawValue = recordingKind?.rawValue
        self.nirsFilePath = nirsFilePath
        self.eegFilePath = eegFilePath
        self.summaryMetricsJSON = summaryMetricsJSON
        self.summaryError = summaryError
        self.cognitiveTaskJSON = cognitiveTaskJSON
        self.nBackTaskJSON = nBackTaskJSON
        self.memoryTaskJSON = memoryTaskJSON
        self.trailMakingTaskJSON = trailMakingTaskJSON
        self.taskGLMAnalysisJSON = taskGLMAnalysisJSON
        self.taskGLMAnalysisError = taskGLMAnalysisError
    }

    var device: CaptureDevice {
        CaptureDevice(rawValue: deviceRawValue) ?? .mendiNIRS
    }

    var recordingClassification: (kind: RecordingKind?, estimated: Bool) {
        if let recordingKindRawValue, let kind = RecordingKind(rawValue: recordingKindRawValue) {
            return (kind, false)
        }
        if device == .cognitiveOnly || cognitiveTaskJSON != nil || nBackTaskJSON != nil
            || memoryTaskJSON != nil || trailMakingTaskJSON != nil {
            return (.cognitive, false)
        }
        guard durationSeconds.isFinite, durationSeconds > 0 else { return (nil, true) }
        // Older live recordings can also last two minutes. This is explicitly an
        // estimate, with a five-second allowance for capture/timer scheduling.
        return ((115...125).contains(durationSeconds) ? .quick : .live, true)
    }

    @MainActor var eegUnavailableMessage: String? {
        guard device.includesEEG else { return "EEG was not collected." }
        if summaryMetrics?.alphaBetaRatio != nil { return nil }
        if eegFilePath == nil { return "No EEG samples were recorded." }
        if let fraction = summaryMetrics?.eegArtifactFraction, fraction > 0.5 {
            return "EEG signal did not pass quality checks."
        }
        if summaryError != nil {
            return "EEG summary is unavailable because recording analysis could not be completed."
        }
        if let metrics = summaryMetrics,
           metrics.alphaToDeltaRatio != nil || metrics.betaToDeltaRatio != nil {
            return "EEG alpha / beta ratio could not be calculated."
        }
        return "EEG signal did not provide enough valid data to pass analysis quality checks."
    }

    @MainActor var summaryMetrics: SessionSummaryMetrics? {
        guard let summaryMetricsJSON,
              let data = summaryMetricsJSON.data(using: .utf8)
        else { return nil }
        return try? JSONDecoder().decode(SessionSummaryMetrics.self, from: data).usingCurrentFlowScale(for: device)
    }

    @MainActor var cognitiveTask: CognitiveTaskPerformance? {
        guard let cognitiveTaskJSON,
              let data = cognitiveTaskJSON.data(using: .utf8)
        else { return nil }
        return try? JSONDecoder().decode(CognitiveTaskPerformance.self, from: data)
    }

    @MainActor var nBackTask: NBackTaskPerformance? {
        guard let nBackTaskJSON,
              let data = nBackTaskJSON.data(using: .utf8)
        else { return nil }
        return try? JSONDecoder().decode(NBackTaskPerformance.self, from: data)
    }

    @MainActor var memoryTask: MemoryTaskPerformance? {
        guard let memoryTaskJSON,
              let data = memoryTaskJSON.data(using: .utf8)
        else { return nil }
        return try? JSONDecoder().decode(MemoryTaskPerformance.self, from: data)
    }

    @MainActor var trailMakingTask: TrailMakingTaskPerformance? {
        guard let trailMakingTaskJSON,
              let data = trailMakingTaskJSON.data(using: .utf8)
        else { return nil }
        return try? JSONDecoder().decode(TrailMakingTaskPerformance.self, from: data)
    }

    @MainActor var taskGLMAnalysis: TaskGLMAnalysis? {
        guard let taskGLMAnalysisJSON,
              let data = taskGLMAnalysisJSON.data(using: .utf8)
        else { return nil }
        return try? JSONDecoder().decode(TaskGLMAnalysis.self, from: data)
    }
}

enum DeviceRuntime {
    static let muse = MuseManager()
}
