import Foundation

struct RecordingDataFile: Codable {
    /// Increment when the on-disk recording contract changes incompatibly.
    static let currentFormatVersion = 2

    let formatVersion: Int
    let sessionID: UUID
    let profileID: UUID
    var participantSessionID: UUID?
    let profileName: String
    let device: String
    let deviceName: String
    let startedAt: Date
    let completedAt: Date
    let durationSeconds: Double
    let qualityPassed: Bool
    let qualityWarning: String
    var nirs: RecordingSignalData?
    let eeg: RecordingSignalData?
    var summaryMetrics: SessionSummaryMetrics?
    var summaryError: String?
    var cognitiveTask: CognitiveTaskPerformance?
    var nBackTask: NBackTaskPerformance?
    var memoryTask: MemoryTaskPerformance?
    var trailMakingTask: TrailMakingTaskPerformance?
    var taskGLMAnalysis: TaskGLMAnalysis?
    var taskGLMAnalysisError: String?
    var recordingKind: RecordingKind?

    static func read(from url: URL) throws -> RecordingDataFile {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(RecordingDataFile.self, from: Data(contentsOf: url))
    }

    func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    init(
        sessionID: UUID,
        profileID: UUID,
        participantSessionID: UUID? = nil,
        profileName: String,
        device: CaptureDevice,
        startedAt: Date,
        completedAt: Date,
        durationSeconds: Double,
        qualityPassed: Bool,
        qualityWarning: String,
        nirs: RecordingSignalData?,
        eeg: RecordingSignalData?,
        recordingKind: RecordingKind? = nil,
        cognitiveTask: CognitiveTaskPerformance? = nil,
        nBackTask: NBackTaskPerformance? = nil,
        memoryTask: MemoryTaskPerformance? = nil,
        trailMakingTask: TrailMakingTaskPerformance? = nil,
        taskGLMAnalysis: TaskGLMAnalysis? = nil,
        taskGLMAnalysisError: String? = nil
    ) {
        formatVersion = Self.currentFormatVersion
        self.sessionID = sessionID
        self.profileID = profileID
        self.participantSessionID = participantSessionID
        self.profileName = profileName
        self.device = device.rawValue
        deviceName = device.title
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.durationSeconds = durationSeconds
        self.qualityPassed = qualityPassed
        self.qualityWarning = qualityWarning
        self.nirs = nirs
        self.eeg = eeg
        self.recordingKind = recordingKind
        summaryMetrics = nil
        summaryError = nil
        self.cognitiveTask = cognitiveTask
        self.nBackTask = nBackTask
        self.memoryTask = memoryTask
        self.trailMakingTask = trailMakingTask
        self.taskGLMAnalysis = taskGLMAnalysis
        self.taskGLMAnalysisError = taskGLMAnalysisError
    }
}

struct RecordingSignalData: Codable {
    let sampleRateHz: Double
    let timeSeconds: [Double]
    let columns: [String: [Double]]
}
