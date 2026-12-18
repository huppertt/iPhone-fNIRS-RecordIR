//
//  MuseRecordingWriter.swift
//  MuseKit
//
//  Writes decoded Muse samples to disk as one CSV file per sensor modality (eeg.csv,
//  optics.csv, accgyro.csv, battery.csv), plus a shared events.tsv for timestamped event marks
//  (e.g. from `SBU_MUSE_Extension`'s Muse Block Start/End/Fixed Duration Event Components).
//  This replaces writing raw GATT hex bytes to a single log file.
//
//  Each CSV's first column is `time` (Unix epoch seconds, UTC), followed by one column per
//  channel using the same channel names OpenMuse uses, so files stay easy to cross-reference
//  with the Python tooling.
//

import Foundation

/// Creates and appends to one recording session's per-modality data files.
public final class MuseRecordingWriter {
    /// Directory containing this session's files (`eeg.csv`, `optics.csv`, `accgyro.csv`,
    /// `battery.csv`, `events.tsv` -- only the files actually written to will exist).
    public let sessionDirectoryURL: URL

    /// Which sensor modalities to actually write to disk, set from the task's
    /// `MuseTaskConfiguration.record` flags. `nil` (the default) writes every modality, matching
    /// pre-sidecar behaviour for any task without a JSON sidecar. Battery is always written
    /// regardless of this setting (it's not one of the three user-facing modalities and is tiny).
    public var enabledSensorTypes: Set<MuseSensorType>?

    private var fileHandles: [MuseSensorType: FileHandle] = [:]
    private var headerWritten: Set<MuseSensorType> = []
    private var eventsFileHandle: FileHandle?

    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// Creates a new timestamped session subdirectory under `baseDirectory` named
    /// `<taskName>_<ISO8601 timestamp>` and prepares it for writing.
    public init(baseDirectory: URL, sessionName: String) throws {
        let sanitized = sessionName.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
        let timestamp = Self.isoFormatter.string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let directoryName = "\(sanitized)_\(timestamp)"
        let directoryURL = baseDirectory.appendingPathComponent(directoryName, isDirectory: true)

        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        self.sessionDirectoryURL = directoryURL
    }

    /// Appends every sample in `batches` to its sensor type's CSV file (skipping any sensor type
    /// not in `enabledSensorTypes`, if set -- except `.battery`, which is always written),
    /// writing a header row the first time a given sensor type is seen.
    public func write(batches: [MuseDecodedBatch]) {
        for batch in batches where !batch.samples.isEmpty {
            if let enabledSensorTypes, batch.sensorType != .battery, !enabledSensorTypes.contains(batch.sensorType) {
                continue
            }
            let handle = fileHandle(for: batch.sensorType)

            if !headerWritten.contains(batch.sensorType) {
                let header = (["time"] + batch.channelLabels).joined(separator: ",") + "\n"
                handle.write(Data(header.utf8))
                headerWritten.insert(batch.sensorType)
            }

            var lines = ""
            for sample in batch.samples {
                let valueStrings = sample.values.map { String(format: "%.6f", $0) }
                lines += (["\(sample.time)"] + valueStrings).joined(separator: ",") + "\n"
            }
            handle.write(Data(lines.utf8))
        }
    }

    /// Appends one event mark to `events.tsv` as `<ISO8601 timestamp>\t<label>\t<type>`, where
    /// `type` is `"start"`, `"end"`, `"duration=<seconds>"`, or empty for a plain one-off mark
    /// with no associated kind (e.g. sent directly from a Code Component without one of the
    /// three Muse event Components).
    public func recordEvent(label: String, type: String = "", at date: Date = Date()) {
        if eventsFileHandle == nil {
            let url = sessionDirectoryURL.appendingPathComponent("events.tsv")
            FileManager.default.createFile(atPath: url.path, contents: Data("time\tlabel\ttype\n".utf8))
            eventsFileHandle = try? FileHandle(forWritingTo: url)
            eventsFileHandle?.seekToEndOfFile()
        }
        let sanitize: (String) -> String = {
            $0.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
        }
        let line = "\(Self.isoFormatter.string(from: date))\t\(sanitize(label))\t\(sanitize(type))\n"
        eventsFileHandle?.write(Data(line.utf8))
    }

    /// Closes all open file handles. Safe to call more than once.
    public func close() {
        for handle in fileHandles.values {
            try? handle.close()
        }
        fileHandles.removeAll()
        try? eventsFileHandle?.close()
        eventsFileHandle = nil
    }

    private func fileHandle(for sensorType: MuseSensorType) -> FileHandle {
        if let existing = fileHandles[sensorType] {
            return existing
        }
        let fileName: String
        switch sensorType {
        case .eeg: fileName = "eeg.csv"
        case .optics: fileName = "optics.csv"
        case .accGyro: fileName = "accgyro.csv"
        case .battery: fileName = "battery.csv"
        case .unknown: fileName = "unknown.csv"
        }
        let url = sessionDirectoryURL.appendingPathComponent(fileName)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let handle = (try? FileHandle(forWritingTo: url)) ?? FileHandle.nullDevice
        handle.seekToEndOfFile()
        fileHandles[sensorType] = handle
        return handle
    }
}
