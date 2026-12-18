//
//  MusePacketParser.swift
//  MuseKit
//
//  Port of `_parse_packets` / `_parse_data_subpackets` from `OpenMuse/OpenMuse/decode.py`.
//
//  Message Structure:
//  ------------------
//  Each BLE MESSAGE (one characteristic notification payload) contains one or more PACKETS.
//  Each PACKET has a 14-byte header followed by a data section containing multiple DATA
//  SUBPACKETS:
//
//  MESSAGE (one BLE characteristic notification)
//    └─ PACKET (14-byte header + data section)
//         ├─ First Subpacket: Raw sensor data (no TAG, no header)
//         └─ Additional Subpackets: [TAG (1 byte)][Header (4 bytes)][Data (variable)]
//

import Foundation

let museProtocolPacketHeaderSize = 14
let museProtocolSubpacketHeaderSize = 5
let museProtocolDeviceClockHz = 256_000.0

/// One 14-byte-header packet parsed out of a raw BLE message payload.
struct MusePacket {
    let pktLen: UInt8
    let pktIndex: UInt8
    /// Raw 32-bit device clock tick (256 kHz resolution).
    let pktTimeRaw: UInt32
    /// `pktTimeRaw` converted to seconds.
    let pktTime: Double
    let pktID: UInt8
    let pktType: MuseSensorType?
    let pktValid: Bool
    /// Everything after the 14-byte header.
    let pktData: Data
}

/// One decodable (or skippable) chunk of sensor data within a packet's data section.
struct MuseRawSubpacket {
    let sensorType: MuseSensorType
    /// TAG byte identifying the sensor configuration (see `MuseSensorConfigTable`).
    let tagByte: UInt8
    /// `nil` for a packet's first (un-tagged) subpacket, which carries no index of its own.
    let subpktIndex: UInt8?
    let dataBytes: Data
}

enum MusePacketParser {
    /// Splits a raw BLE message payload into its constituent packets.
    static func parsePackets(payload: Data) -> [MusePacket] {
        var packets: [MusePacket] = []
        let bytes = [UInt8](payload)
        var offset = 0

        while offset < bytes.count {
            guard offset + museProtocolPacketHeaderSize <= bytes.count else { break }

            let pktLen = bytes[offset]
            guard offset + Int(pktLen) <= bytes.count, pktLen > 0 else { break }

            let pktBytes = Array(bytes[offset..<(offset + Int(pktLen))])

            let pktIndex = pktBytes[1]
            let pktTimeRaw = UInt32(pktBytes[2]) | (UInt32(pktBytes[3]) << 8)
                | (UInt32(pktBytes[4]) << 16) | (UInt32(pktBytes[5]) << 24)
            let pktTime = Double(pktTimeRaw) / museProtocolDeviceClockHz
            let pktID = pktBytes[9]

            let config = MuseSensorConfigTable.sensors[pktID]
            let pktType = config?.type

            let pktValid = pktType != nil && Int(pktLen) == pktBytes.count
                && Int(pktLen) >= museProtocolPacketHeaderSize

            let pktData: Data = pktBytes.count > museProtocolPacketHeaderSize
                ? Data(pktBytes[museProtocolPacketHeaderSize...])
                : Data()

            packets.append(
                MusePacket(
                    pktLen: pktLen,
                    pktIndex: pktIndex,
                    pktTimeRaw: pktTimeRaw,
                    pktTime: pktTime,
                    pktID: pktID,
                    pktType: pktType,
                    pktValid: pktValid,
                    pktData: pktData
                )
            )

            offset += Int(pktLen)
        }

        return packets
    }

    /// Splits a packet's data section into its first (un-tagged) subpacket plus any additional
    /// TAG-prefixed subpackets.
    static func parseSubpackets(of packet: MusePacket) -> [MuseRawSubpacket] {
        var subpackets: [MuseRawSubpacket] = []
        let data = [UInt8](packet.pktData)
        var offset = 0

        // First subpacket: no TAG, no header -- just raw sensor data of the packet's own type.
        if packet.pktValid, let firstType = packet.pktType {
            let firstDataLen = MuseSensorConfigTable.sensors[packet.pktID]?.dataLen ?? 0
            if firstDataLen > 0, offset + firstDataLen <= data.count {
                let firstDataBytes = Data(data[offset..<(offset + firstDataLen)])
                subpackets.append(
                    MuseRawSubpacket(
                        sensorType: firstType,
                        tagByte: packet.pktID,
                        subpktIndex: nil,
                        dataBytes: firstDataBytes
                    )
                )
                offset += firstDataLen
            }
        }

        // Additional subpackets: [TAG][index][3 unknown bytes][data].
        while offset < data.count {
            guard offset + museProtocolSubpacketHeaderSize <= data.count else { break }

            let tagByte = data[offset]
            guard let config = MuseSensorConfigTable.sensors[tagByte] else { break }
            guard config.dataLen > 0 else { break }

            let subpktIndex = data[offset + 1]
            let dataLen = config.dataLen

            guard offset + museProtocolSubpacketHeaderSize + dataLen <= data.count else { break }

            let dataStart = offset + museProtocolSubpacketHeaderSize
            let dataBytes = Data(data[dataStart..<(dataStart + dataLen)])

            subpackets.append(
                MuseRawSubpacket(
                    sensorType: config.type,
                    tagByte: tagByte,
                    subpktIndex: subpktIndex,
                    dataBytes: dataBytes
                )
            )

            offset += museProtocolSubpacketHeaderSize + dataLen
        }

        return subpackets
    }
}
