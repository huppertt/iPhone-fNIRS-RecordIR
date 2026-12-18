import Foundation
import ZIPFoundation

nonisolated struct ProfileDataSnapshot: Codable, Sendable {
    nonisolated struct Session: Codable, Sendable {
        let id: UUID
        let startedAt: Date
    }

    nonisolated struct Recording: Codable, Sendable {
        let id: UUID
        let participantSessionID: UUID?
        let device: String
        let startedAt: Date
        let durationSeconds: Double
        let qualityPassed: Bool
        let qualityWarning: String
        let recordingKind: String?
        let nirsFile: String?
        let eegFile: String?
        let summaryMetricsJSON: String?
        let summaryError: String?
        let cognitiveTaskJSON: String?
        let nBackTaskJSON: String?
        let memoryTaskJSON: String?
        let trailMakingTaskJSON: String?
        let taskGLMAnalysisJSON: String?
        let taskGLMAnalysisError: String?
    }

    let formatVersion: Int
    let profileID: UUID
    let profileName: String
    let profileCreatedAt: Date
    let exportedAt: Date
    let sessions: [Session]
    let recordings: [Recording]

    @MainActor
    init(profile: ParticipantProfile, sessions: [ParticipantSession], recordings: [RecordingSession]) throws {
        formatVersion = 1
        profileID = profile.id
        profileName = profile.name
        profileCreatedAt = profile.createdAt
        exportedAt = .now
        self.sessions = sessions.filter { $0.profileID == profile.id }.map { Session(id: $0.id, startedAt: $0.startedAt) }
        self.recordings = try recordings.filter { $0.profileID == profile.id }.map { record in
            func relative(_ path: String?) throws -> String? {
                guard let path else { return nil }
                let parts = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
                guard let root = parts.lastIndex(of: "fNIIRSRecordings"),
                      parts.count > root + 2, parts[root + 1] == profile.id.uuidString else {
                    throw ProfileTransferError.invalidFile
                }
                return parts[(root + 2)...].joined(separator: "/")
            }
            return Recording(
                id: record.id, participantSessionID: record.participantSessionID, device: record.deviceRawValue,
                startedAt: record.startedAt, durationSeconds: record.durationSeconds, qualityPassed: record.qualityPassed,
                qualityWarning: record.qualityWarning, recordingKind: record.recordingKindRawValue,
                nirsFile: try relative(record.nirsFilePath), eegFile: try relative(record.eegFilePath),
                summaryMetricsJSON: record.summaryMetricsJSON, summaryError: record.summaryError,
                cognitiveTaskJSON: record.cognitiveTaskJSON, nBackTaskJSON: record.nBackTaskJSON,
                memoryTaskJSON: record.memoryTaskJSON, trailMakingTaskJSON: record.trailMakingTaskJSON,
                taskGLMAnalysisJSON: record.taskGLMAnalysisJSON, taskGLMAnalysisError: record.taskGLMAnalysisError
            )
        }
    }
}

nonisolated enum ProfileTransferError: LocalizedError {
    case wifiRequired, invalidFile, serverUnavailable, invalidRequest, archiveFailed

    var errorDescription: String? {
        switch self {
        case .wifiRequired: "Connect the iPhone to a local Wi-Fi network before starting a transfer."
        case .invalidFile: "A saved data file is outside this profile's data folder or is a symbolic link. Transfer was stopped to protect other files."
        case .serverUnavailable: "The local transfer could not start. Allow Local Network access in Settings, and check that both devices are on the same private Wi-Fi."
        case .invalidRequest: "The browser sent an unsupported transfer request."
        case .archiveFailed: "The profile ZIP could not be verified."
        }
    }
}

nonisolated struct ProfileDataPackage: Sendable {
    nonisolated struct Manifest: Codable {
        let formatVersion: Int
        let profileID: UUID
        let files: [String]
        let missingReferencedFiles: [String]
        let notes: String
    }

    let directory: URL
    let zipURL: URL
    let missingFiles: [String]

    static func build(snapshot: ProfileDataSnapshot, documents: URL, temporaryRoot: URL = FileManager.default.temporaryDirectory) throws -> Self {
        let fm = FileManager.default
        let directory = temporaryRoot.appendingPathComponent("fNIIRSRecordIR-Transfer-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            let payload = directory.appendingPathComponent("ProfileData", isDirectory: true)
            let raw = payload.appendingPathComponent("data", isDirectory: true)
            try fm.createDirectory(at: raw, withIntermediateDirectories: true)
            let source = documents.resolvingSymlinksInPath().appendingPathComponent("fNIIRSRecordings")
                .appendingPathComponent(snapshot.profileID.uuidString).standardizedFileURL
            let base = documents.resolvingSymlinksInPath().path + "/"
            guard source.resolvingSymlinksInPath().path.hasPrefix(base) else { throw ProfileTransferError.invalidFile }
            var files: [String] = []
            if fm.fileExists(atPath: source.path) {
                guard source.resolvingSymlinksInPath().path == source.path else { throw ProfileTransferError.invalidFile }
                var enumerationError: Error?
                guard let enumerator = fm.enumerator(
                    at: source, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                    errorHandler: { _, error in enumerationError = error; return false }
                ) else { throw ProfileTransferError.invalidFile }
                for case let url as URL in enumerator {
                    try Task.checkCancellation()
                    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    let resolved = url.resolvingSymlinksInPath()
                    guard values.isSymbolicLink != true,
                          resolved.path.hasPrefix(source.path + "/") else {
                        throw ProfileTransferError.invalidFile
                    }
                    guard values.isRegularFile == true else { continue }
                    let relative = resolved.pathComponents.dropFirst(source.pathComponents.count).joined(separator: "/")
                    let target = raw.appendingPathComponent(relative)
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.copyItem(at: url, to: target)
                    files.append(relative)
                }
                if let enumerationError { throw enumerationError }
            }
            let referenced = Set(snapshot.recordings.flatMap { [$0.nirsFile, $0.eegFile].compactMap { $0 } })
            let missing = referenced.subtracting(files).sorted()
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN")
            try encoder.encode(snapshot).write(to: payload.appendingPathComponent("profile.json"), options: .atomic)
            let manifest = Manifest(
                formatVersion: 1, profileID: snapshot.profileID, files: files.sorted(),
                missingReferencedFiles: missing,
                notes: "profile.json contains profile/session metadata, cognitive results, and summaries. Raw files are under data/ using relative paths. Missing files are explicitly listed; original phone data is unchanged. This ZIP is not encrypted."
            )
            try encoder.encode(manifest).write(to: payload.appendingPathComponent("manifest.json"), options: .atomic)
            try Task.checkCancellation()
            let zip = directory.appendingPathComponent("fNIIRSRecordIR-ProfileData.zip")
            try fm.zipItem(at: payload, to: zip)
            try Task.checkCancellation()
            guard (try zip.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 0 else {
                throw ProfileTransferError.archiveFailed
            }
            try fm.removeItem(at: payload)
            return Self(directory: directory, zipURL: zip, missingFiles: missing)
        } catch {
            do { try fm.removeItem(at: directory) }
            catch let cleanup { throw NSError(domain: "ProfileTransfer", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "\(error.localizedDescription) Temporary package cleanup failed: \(cleanup.localizedDescription)"
            ]) }
            throw error
        }
    }

    func remove() throws { try FileManager.default.removeItem(at: directory) }
}
