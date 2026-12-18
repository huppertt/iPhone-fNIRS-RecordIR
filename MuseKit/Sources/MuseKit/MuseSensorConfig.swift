//
//  MuseSensorConfig.swift
//  MuseKit
//
//  Port of the `SENSORS` table and scaling/channel-label constants from
//  `OpenMuse/OpenMuse/decode.py`. Keep this file's values in exact sync with that module --
//  it is the single source of truth for the Muse S BLE packet format.
//

import Foundation

/// The four decodable sensor families a Muse S packet's TAG byte can identify.
public enum MuseSensorType: String, CaseIterable, Hashable {
    case eeg = "EEG"
    case accGyro = "ACCGYRO"
    case optics = "OPTICS"
    case battery = "BATTERY"
    case unknown = "Unknown"
}

/// Static configuration for one TAG byte: what kind of sensor it is, how many channels/samples
/// it carries per subpacket, its nominal sampling rate, and the subpacket's data length in bytes.
public struct MuseSensorConfig {
    public let type: MuseSensorType
    public let nChannels: Int
    public let nSamples: Int
    public let rate: Double
    public let dataLen: Int
}

public enum MuseSensorConfigTable {
    /// Maps TAG byte -> sensor configuration. Mirrors `decode.SENSORS` exactly.
    public static let sensors: [UInt8: MuseSensorConfig] = [
        0x11: MuseSensorConfig(type: .eeg, nChannels: 4, nSamples: 4, rate: 256.0, dataLen: 28),
        0x12: MuseSensorConfig(type: .eeg, nChannels: 8, nSamples: 2, rate: 256.0, dataLen: 28),
        0x34: MuseSensorConfig(type: .optics, nChannels: 4, nSamples: 3, rate: 64.0, dataLen: 30),
        0x35: MuseSensorConfig(type: .optics, nChannels: 8, nSamples: 2, rate: 64.0, dataLen: 40),
        0x36: MuseSensorConfig(type: .optics, nChannels: 16, nSamples: 1, rate: 64.0, dataLen: 40),
        0x47: MuseSensorConfig(type: .accGyro, nChannels: 6, nSamples: 3, rate: 52.0, dataLen: 36),
        // Payload/purpose unresolved; not decodable, kept only so parsing can skip it cleanly.
        0x53: MuseSensorConfig(type: .unknown, nChannels: 0, nSamples: 0, rate: 0.0, dataLen: 24),
        // New-firmware battery/status packet: battery percent is the first 2 bytes; the rest of
        // the (variable-length, 188-230 byte) payload is unresolved. `dataLen` is the minimum
        // observed length; the decoder only ever reads the first 2 bytes.
        0x88: MuseSensorConfig(type: .battery, nChannels: 1, nSamples: 1, rate: 0.2, dataLen: 188),
        0x98: MuseSensorConfig(type: .battery, nChannels: 1, nSamples: 1, rate: 1.0, dataLen: 20),
    ]
}

// MARK: - Scaling constants

public enum MuseScale {
    public static let accel: Float = 0.0000610352
    public static let gyro: Float = -0.0074768
    public static let optics: Float = 1.0 / 32768.0
    public static let eeg: Float = 1450.0 / 16383.0
}

// MARK: - Optics16 (preset p1041) wavelength assignment

/// Global, single-source-of-truth wavelength (nm) assignment for the 4 "color" blocks of a
/// 16-channel (Optics16, preset `p1041`) optics packet. Mirrors
/// `OPTICS16_BLOCK_WAVELENGTH_NM` in `Example_fNIRS.ipynb` -- **keep these two definitions in
/// sync**.
///
/// Confirmed via live BLE testing on a worn Muse S device (see the notebook for the full
/// evidence writeup): OpenMuse's own `OPTICS_*` column names (see `MuseChannelLabels.optics`
/// below) do not mean what their suffixes suggest for this preset. The 16 raw channel slots
/// are actually laid out as 4 blocks of 4, one block per "color", cycling
/// `[block0, block1, block2, block3]`, and each block's 4 values are always ordered
/// `[SHORT_LEFT, SHORT_RIGHT, LONG_LEFT, LONG_RIGHT]`.
///
/// - `block0` is *confirmed* to be 660nm (red): its amplitude collapses ~500-700x at long
///   vs. short separation, matching the well-known tissue-optics fact that red light
///   scatters/absorbs far more strongly than NIR/IR.
/// - `block1` is *confirmed* to be the AMBIENT/dark-reference block: it is essentially
///   distance/position-invariant, meaning the device's own analog front-end already
///   subtracts ambient light before the wavelength channels reach these values.
/// - `block2` and `block3` are both "long-reaching" NIR/IR wavelengths; attenuation alone
///   can't distinguish which is 850nm vs 730nm. This is currently assumed to be
///   `block2 = 850nm`, `block3 = 730nm` (see the notebook's cardiac-vs-respiratory
///   hemoglobin check for the supporting -- currently inconclusive -- physiological
///   evidence).
///
/// **THIS IS THE ONE PLACE TO CHANGE** if future data indicates the block2/block3 identity is
/// backwards: swap the two values below and `MuseChannelLabels.optics16` (and therefore every
/// `optics.csv` column name written going forward) will follow automatically.
public enum MuseOptics16Wavelength {
    /// nm, or `nil` for a non-wavelength (ambient/dark-reference) block.
    public static let block0Nm: Double? = 660   // confirmed: red
    public static let block1Nm: Double? = nil   // confirmed: ambient/dark reference
    public static let block2Nm: Double? = 850   // ASSUMPTION -- swap with block3Nm if evidence says otherwise
    public static let block3Nm: Double? = 730   // ASSUMPTION -- swap with block2Nm if evidence says otherwise
}

// MARK: - Channel labels

public enum MuseChannelLabels {
    public static let eeg = [
        "EEG_TP9", "EEG_AF7", "EEG_AF8", "EEG_TP10",
        "AUX_1", "AUX_2", "AUX_3", "AUX_4",
    ]

    public static let accGyro = [
        "ACC_X", "ACC_Y", "ACC_Z", "GYRO_X", "GYRO_Y", "GYRO_Z",
    ]

    /// OpenMuse's own optics channel names. **Do not trust the wavelength/position implied by
    /// these suffixes for the Optics16 (`p1041`) preset** -- they are known to be mislabeled
    /// (see `MuseOptics16Wavelength`). Kept only for reference/backwards compatibility with
    /// files recorded before the fix; `optics16` below is the physically-correct table now
    /// used to label recorded Optics16 data.
    public static let optics = [
        "OPTICS_LO_NIR", "OPTICS_RO_NIR", "OPTICS_LO_IR", "OPTICS_RO_IR",
        "OPTICS_LI_NIR", "OPTICS_RI_NIR", "OPTICS_LI_IR", "OPTICS_RI_IR",
        "OPTICS_LO_RED", "OPTICS_RO_RED", "OPTICS_LO_AMB", "OPTICS_RO_AMB",
        "OPTICS_LI_RED", "OPTICS_RI_RED", "OPTICS_LI_AMB", "OPTICS_RI_AMB",
    ]

    /// Physically-meaningful channel names for a 16-channel (Optics16, `p1041`) optics
    /// packet, e.g. `OPTICS_SHORT_LEFT_660`, `OPTICS_LONG_RIGHT_AMB`, ..., built from
    /// `MuseOptics16Wavelength`'s block -> wavelength assignment. Index `i` here corresponds
    /// exactly to raw decoded channel index `i` (block = i / 4, position = i % 4), matching
    /// `MuseSampleDecoder.decodeOptics`'s channel ordering.
    public static let optics16: [String] = {
        let positions = ["SHORT_LEFT", "SHORT_RIGHT", "LONG_LEFT", "LONG_RIGHT"]
        let blockWavelengthsNm: [Double?] = [
            MuseOptics16Wavelength.block0Nm,
            MuseOptics16Wavelength.block1Nm,
            MuseOptics16Wavelength.block2Nm,
            MuseOptics16Wavelength.block3Nm,
        ]
        return blockWavelengthsNm.flatMap { nm -> [String] in
            let wavelengthTag = nm.map { String(format: "%.0f", $0) } ?? "AMB"
            return positions.map { "OPTICS_\($0)_\(wavelengthTag)" }
        }
    }()

    public static let battery = ["BATTERY_PERCENT"]

    /// Mirrors `decode.select_eeg_channels`.
    public static func selectEEG(count: Int) -> [String] {
        if count <= eeg.count { return Array(eeg.prefix(count)) }
        return (0..<count).map { String(format: "EEG_%02d", $0 + 1) }
    }

    /// Mirrors `decode._OPTICS_INDEXES` / `decode.select_optics_channels`, except for the
    /// 16-channel case, which uses the corrected `optics16` names instead of OpenMuse's
    /// mislabeled `optics` table (see `MuseOptics16Wavelength`). The 8- and 4-channel presets'
    /// raw layouts have not been independently validated the way Optics16/`p1041` has, so they
    /// keep using the old (unvalidated) `optics` table for now.
    private static let opticsIndexes: [Int: [Int]] = [
        4: [4, 5, 6, 7],
        8: Array(0..<8),
    ]

    public static func selectOptics(count: Int) -> [String] {
        if count == 16 { return optics16 }
        if let indices = opticsIndexes[count] {
            return indices.map { optics[$0] }
        }
        return (0..<count).map { String(format: "OPTICS_%02d", $0 + 1) }
    }
}
