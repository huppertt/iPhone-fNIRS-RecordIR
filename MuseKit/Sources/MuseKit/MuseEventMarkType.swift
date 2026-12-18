//
//  MuseEventMarkType.swift
//  MuseKit
//
//  What kind of event mark a `MuseManager.recordEvent(label:type:)` call represents, sent by the
//  SBU_MUSE_Extension PsychoJS plugin's Muse Block Start / Muse Block End / Muse Fixed Duration
//  Event Components via the `museMarker` WKWebView bridge (see `PsychoPyTaskView.swift`).
//

import Foundation

public enum MuseEventMarkType: Equatable {
    /// A plain, one-off mark with no start/end/duration semantics (e.g. sent directly from a
    /// Code Component rather than one of the three Muse event Components).
    case plain
    /// From a Muse Block Start Component: begins an indefinite "1" segment for this event name
    /// in the real-time design matrix, until a matching `.end` mark arrives.
    case start
    /// From a Muse Block End Component: ends the segment begun by a matching `.start` mark.
    case end
    /// From a Muse Fixed Duration Event Component: begins a "1" segment for this event name that
    /// automatically expires after `seconds`.
    case duration(seconds: Double)
    /// From a StartMUSE Component: tells `MuseManager` to begin keeping/writing/processing Muse
    /// sample data (previously-arrived data, e.g. during a task's instructions period, is
    /// discarded). Does not itself drive the event design matrix.
    case startAcquisition
    /// From a StopMUSE Component: tells `MuseManager` to stop Muse data collection now (ends the
    /// recording). Does not itself drive the event design matrix.
    case stopAcquisition

    /// The string written to `events.tsv`'s `type` column: `""` (plain), `"start"`, `"end"`,
    /// `"duration=<seconds>"`, `"startMuse"`, or `"stopMuse"`.
    public var logDescription: String {
        switch self {
        case .plain: return ""
        case .start: return "start"
        case .end: return "end"
        case .duration(let seconds): return "duration=\(seconds)"
        case .startAcquisition: return "startMuse"
        case .stopAcquisition: return "stopMuse"
        }
    }

    /// Parses the `{kind, duration}` fields of the JS bridge's message payload (see
    /// `_BRIDGE_JS` in `SBU_MUSE_Extension.components.museEventComponents`) into a
    /// `MuseEventMarkType`. Falls back to `.plain` for an unrecognized/missing `kind`.
    public static func fromBridgePayload(kind: String?, duration: Double?) -> MuseEventMarkType {
        switch kind {
        case "start": return .start
        case "end": return .end
        case "duration": return .duration(seconds: duration ?? 0)
        case "startMuse": return .startAcquisition
        case "stopMuse": return .stopAcquisition
        default: return .plain
        }
    }
}
