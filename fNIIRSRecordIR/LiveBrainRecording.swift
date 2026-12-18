import Foundation
import SwiftData

/// Joins active acquisition segments on a pause-free time axis without inventing samples.
struct LiveBrainRecording {
    let id = UUID()
    let startedAt = Date()
    private(set) var nirs: RecordingSignalData?
    private(set) var eeg: RecordingSignalData?

    func missingSamplesWarning(for device: CaptureDevice) -> String? {
        let missing = [
            device.includesFNIRS && nirs == nil ? "fNIRS" : nil,
            device.includesEEG && eeg == nil ? "EEG" : nil,
        ].compactMap { $0 }
        return missing.isEmpty ? nil : "No \(missing.joined(separator: " or ")) samples were received. Available signals have been retained."
    }

    mutating func append(
        nirs: [String: [Double]]?,
        eeg: [String: [Double]]?,
        offset: TimeInterval
    ) throws {
        let nextNIRS = try Self.join(self.nirs, columns: nirs, offset: offset)
        let nextEEG = try Self.join(self.eeg, columns: eeg, offset: offset)
        self.nirs = nextNIRS
        self.eeg = nextEEG
    }

    private static func join(
        _ existing: RecordingSignalData?,
        columns: [String: [Double]]?,
        offset: TimeInterval
    ) throws -> RecordingSignalData? {
        guard let columns else { return existing }
        guard offset.isFinite, offset >= 0,
              let times = columns["time"], !times.isEmpty else {
            throw LiveRecordingError.invalidSamples
        }
        let signals = columns.filter { $0.key != "time" }
        let sameChannels = existing.map { Set($0.columns.keys) == Set(signals.keys) } ?? true
        guard let first = times.first, let last = times.last,
              times.count > 1, last > first,
              times.allSatisfy(\.isFinite),
              zip(times, times.dropFirst()).allSatisfy({ $0 < $1 }),
              !signals.isEmpty,
              signals.values.allSatisfy({ $0.count == times.count && $0.allSatisfy(\.isFinite) }),
              sameChannels
        else { throw LiveRecordingError.invalidSamples }
        let rate = Double(times.count - 1) / (last - first)
        // A segment can contain buffered samples beyond the UI clock's last tick.
        let segmentStart = max(offset, existing?.timeSeconds.last.map { $0 + 1 / rate } ?? 0)
        return RecordingSignalData(
            sampleRateHz: existing?.sampleRateHz ?? rate,
            timeSeconds: (existing?.timeSeconds ?? []) + times.map { $0 - first + segmentStart },
            columns: signals.reduce(into: existing?.columns ?? [:]) {
                $0[$1.key, default: []].append(contentsOf: $1.value)
            }
        )
    }

    @MainActor
    func save(
        profileID: UUID,
        profileName: String,
        participantSessionID: UUID?,
        device: CaptureDevice,
        duration: TimeInterval,
        qualityPassed: Bool,
        qualityWarning: String,
        modelContext: ModelContext
    ) throws {
        guard nirs != nil || eeg != nil else { throw LiveRecordingError.noSamples }
        let recordingID = id
        var existing = FetchDescriptor<RecordingSession>(predicate: #Predicate { $0.id == recordingID })
        existing.fetchLimit = 1
        if try !modelContext.fetch(existing).isEmpty { return }
        let missingWarning = missingSamplesWarning(for: device)
        let savedQualityPassed = qualityPassed && missingWarning == nil
        let savedQualityWarning = [qualityWarning, missingWarning].compactMap { $0 }
            .filter { !$0.isEmpty }.joined(separator: " ")
        var file = RecordingDataFile(
            sessionID: id, profileID: profileID, participantSessionID: participantSessionID,
            profileName: profileName, device: device, startedAt: startedAt, completedAt: .now,
            durationSeconds: duration, qualityPassed: savedQualityPassed, qualityWarning: savedQualityWarning,
            nirs: nirs, eeg: eeg, recordingKind: .live
        )
        do {
            func columns(_ data: RecordingSignalData?) -> [String: [Double]]? {
                guard let data else { return nil }
                return data.columns.merging(["time": data.timeSeconds]) { _, times in times }
            }
            file.summaryMetrics = try SessionSummaryAnalyzer.analyzeLive(
                device: device, nirsColumns: columns(nirs), eegColumns: columns(eeg), duration: duration
            )
        } catch {
            // Retain raw data even if a short or noisy recording cannot produce a summary.
            file.summaryError = error.localizedDescription
        }
        let root = try FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        let directory = root.appendingPathComponent("fNIIRSRecordings")
            .appendingPathComponent(profileID.uuidString)
            .appendingPathComponent(participantSessionID?.uuidString ?? "Live")
            .appendingPathComponent(id.uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("session.json")
        try file.write(to: url)
        let summaryJSON = try file.summaryMetrics.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        let record = RecordingSession(
            id: id, profileID: profileID, participantSessionID: participantSessionID,
            device: device, startedAt: startedAt, durationSeconds: duration,
            qualityPassed: savedQualityPassed, qualityWarning: savedQualityWarning,
            recordingKind: .live,
            nirsFilePath: nirs == nil ? nil : url.path,
            eegFilePath: eeg == nil ? nil : url.path,
            summaryMetricsJSON: summaryJSON, summaryError: file.summaryError
        )
        modelContext.insert(record)
        do {
            try modelContext.save()
        } catch {
            modelContext.delete(record)
            throw error
        }
    }

    enum LiveRecordingError: LocalizedError {
        case invalidSamples
        case noSamples

        var errorDescription: String? {
            switch self {
            case .invalidSamples: "Live recording samples were incomplete or misaligned. The recording has been retained for retry."
            case .noSamples: "No usable samples were received from a selected device. Check the connection before recording."
            }
        }
    }
}
