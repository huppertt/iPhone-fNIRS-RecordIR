//
//  MuseBLEProtocol.swift
//  MuseKit
//
//  BLE characteristic UUIDs and command encoding for a Muse S headset.
//  Mirrors `OpenMuse.muse.MuseS` in the OpenMuse Python package so that recordings made with
//  this library stay compatible with `OpenMuse.decode_rawdata()`/analysis tooling.
//

import Foundation
import CoreBluetooth

/// Constants and helpers for talking to a Muse S over BLE.
public enum MuseBLE {
    public static let batteryServiceUUID = CBUUID(string: "180F")
    public static let batteryLevelUUID = CBUUID(string: "2A19")
    public static let controlUUID = CBUUID(string: "273E0001-4C4D-454D-96BE-F03BAC821358")
    public static let eegUUID = CBUUID(string: "273E0013-4C4D-454D-96BE-F03BAC821358")
    public static let otherUUID = CBUUID(string: "273E0014-4C4D-454D-96BE-F03BAC821358")

    /// Characteristics that carry sample data (as opposed to the control channel). Despite the
    /// names, both characteristics can multiplex several sensor types (EEG, optics, accel/gyro,
    /// battery) identified by the per-subpacket TAG byte -- see `MuseSensorConfig`.
    public static let dataCharacteristics: [CBUUID] = [eegUUID, otherUUID]

    /// Preset enabling EEG8 + Optics16 (all optical/PPG/fNIRS channels) + ACC/GYRO + battery.
    /// See OpenMuse/README.md "Presets" table for the full list of documented presets.
    public static let defaultPreset = "p1041"

    /// Standard GATT Battery Level is a single percentage byte, not Muse's streamed SOC.
    static func decodeBatteryLevel(_ data: Data) -> Double? {
        guard data.count == 1, let value = data.first, value <= 100 else { return nil }
        return Double(value)
    }

    /// Muse control replies can split a JSON status field across BLE notifications.
    /// Mirrors OpenMuse's "bp" status field; unlike streamed SOC it is already a percentage.
    struct MuseControlBatteryDecoder {
        private var buffer = ""

        mutating func append(_ data: Data) -> Double? {
            let payload: Data
            if let length = data.first, Int(length) == data.count - 1 {
                payload = Data(data.dropFirst())
            } else {
                payload = data
            }
            buffer = String((buffer + String(decoding: payload, as: UTF8.self)).suffix(4096))
            var latest: Double?
            // Require the field delimiter so a fragment ending in "9" cannot publish 9%
            // when the next notification actually completes the value as "90,".
            while let range = buffer.range(
                of: #""bp"\s*:\s*([0-9]+(?:\.[0-9]+)?)\s*[,}]"#,
                options: .regularExpression
            ) {
                let field = buffer[range]
                if let rawValue = field.split(separator: ":").last,
                   let percent = Double(rawValue.dropLast().trimmingCharacters(in: .whitespacesAndNewlines)),
                   (0...100).contains(percent) {
                    latest = percent
                }
                buffer.removeSubrange(..<range.upperBound)
            }
            return latest
        }
    }

    /// Encode a command token as length-prefixed ASCII, matching
    /// `OpenMuse.muse.MuseS.encode_command`.
    public static func encodeCommand(_ token: String) -> Data? {
        guard !token.isEmpty, let payload = (token + "\n").data(using: .ascii) else { return nil }
        guard payload.count <= 255 else { return nil }
        var data = Data([UInt8(payload.count)])
        data.append(payload)
        return data
    }
}
