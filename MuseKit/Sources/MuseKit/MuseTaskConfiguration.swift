//
//  MuseTaskConfiguration.swift
//  MuseKit
//
//  Mirrors the JSON sidecar schema defined by the SBU_MUSE_Extension PsychoPy plugin
//  (`SBU_MUSE_Extension.task_sidecar`): a `<taskName>.json` file living alongside a task's
//  `.js` file in the app's `PsychoPyTasks` folder, describing which data modalities to record/
//  process and which named events the task's Muse Block Start/End/Fixed Duration Event
//  Components are expected to send.
//
//  Any field -- or the entire sidecar file -- that's missing defaults sensibly (all
//  recording/processing/feedback flags default `true`; `expectedEvents` defaults to `[]`), so
//  older tasks with no sidecar at all keep working exactly as before this feature was added.
//  **Keep this in sync with `SBU_MUSE_Extension.task_sidecar`'s Python-side defaults.**
//

import Foundation

/// Which data modalities to record/process for a task.
public struct MuseRecordFlags: Equatable {
    public var nirs: Bool
    public var eeg: Bool
    public var accel: Bool

    public static let allEnabled = MuseRecordFlags(nirs: true, eeg: true, accel: true)

    public init(nirs: Bool = true, eeg: Bool = true, accel: Bool = true) {
        self.nirs = nirs
        self.eeg = eeg
        self.accel = accel
    }

    /// The `MuseSensorType`s corresponding to the enabled flags (`.optics` for `nirs`, `.eeg`
    /// for `eeg`, `.accGyro` for `accel`). Used as `MuseRecordingWriter.enabledSensorTypes`.
    public var enabledSensorTypes: Set<MuseSensorType> {
        var types: Set<MuseSensorType> = []
        if nirs { types.insert(.optics) }
        if eeg { types.insert(.eeg) }
        if accel { types.insert(.accGyro) }
        return types
    }
}

/// Per-task configuration loaded from a task's JSON sidecar file (see file header). Controls
/// which data modalities are recorded/processed, whether the live neurofeedback view is shown,
/// and which named events drive the real-time event design matrix.
public struct MuseTaskConfiguration: Equatable {
    public var record: MuseRecordFlags
    public var enableRealtimeProcessing: Bool
    public var enableNeuroFeedback: Bool
    public var expectedEvents: [String]
    /// Kalman process noise (`Q`) for the real-time GLM (`MuseKalmanGLMProcessor`), applied
    /// uniformly to every model parameter each update -- matches nirs-toolbox's
    /// `nirs.realtime.modules.KalmanGLM.Q` property exactly (same default of 0). From the JSON
    /// sidecar's `"glm_Q"` field.
    public var glmQ: Double
    /// Free-text description of the task, shown in `TaskSelectionView` below the task picker.
    /// From the JSON sidecar's `"Description"` field; defaults to an empty string.
    public var description: String

    /// The defaults used when a task has no sidecar file at all, or when individual fields are
    /// missing from an otherwise-present sidecar file.
    public static let `default` = MuseTaskConfiguration(
        record: .allEnabled,
        enableRealtimeProcessing: true,
        enableNeuroFeedback: true,
        expectedEvents: [],
        glmQ: 0,
        description: ""
    )

    public init(
        record: MuseRecordFlags,
        enableRealtimeProcessing: Bool,
        enableNeuroFeedback: Bool,
        expectedEvents: [String],
        glmQ: Double = 0,
        description: String = ""
    ) {
        self.record = record
        self.enableRealtimeProcessing = enableRealtimeProcessing
        self.enableNeuroFeedback = enableNeuroFeedback
        self.expectedEvents = expectedEvents
        self.glmQ = glmQ
        self.description = description
    }

    /// Loads a `MuseTaskConfiguration` from the JSON file at `url`, filling in any missing top-
    /// level fields (and any missing `record` sub-fields) with `.default`'s values. Returns
    /// `.default` unchanged (never throws) if `url` doesn't exist or can't be parsed -- mirroring
    /// `SBU_MUSE_Extension.task_sidecar.load_task_sidecar()`'s behaviour, since a missing sidecar
    /// is the normal case for any task authored before this feature existed.
    public static func load(from url: URL) -> MuseTaskConfiguration {
        guard let data = try? Data(contentsOf: url) else { return .default }
        return decode(from: data)
    }

    /// Same as `load(from:)`, but from an in-memory JSON blob (mainly for tests).
    public static func decode(from data: Data) -> MuseTaskConfiguration {
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .default
        }

        var record = MuseRecordFlags.allEnabled
        if let rawRecord = raw["record"] as? [String: Any] {
            if let nirs = rawRecord["NIRS"] as? Bool { record.nirs = nirs }
            if let eeg = rawRecord["EEG"] as? Bool { record.eeg = eeg }
            if let accel = rawRecord["Accel"] as? Bool { record.accel = accel }
        }

        let enableRealtimeProcessing = (raw["enable_realtime_processing"] as? Bool) ?? true
        let enableNeuroFeedback = (raw["enable_neuro_feedback"] as? Bool) ?? true
        let expectedEvents = (raw["expected_events"] as? [Any])?.compactMap { $0 as? String } ?? []
        let glmQ = (raw["glm_Q"] as? NSNumber)?.doubleValue ?? 0
        let description = (raw["Description"] as? String) ?? ""

        return MuseTaskConfiguration(
            record: record,
            enableRealtimeProcessing: enableRealtimeProcessing,
            enableNeuroFeedback: enableNeuroFeedback,
            expectedEvents: expectedEvents,
            glmQ: glmQ,
            description: description
        )
    }
}
