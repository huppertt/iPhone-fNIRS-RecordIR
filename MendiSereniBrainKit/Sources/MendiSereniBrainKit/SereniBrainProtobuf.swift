//
//  protobuff.swift
//  NIRS_EEG
//
//  Created by Theodore Huppert on 8/13/26.
//

import Foundation
import CoreBluetooth

// Generic structure to hold schema-less decoded protobuf data
enum ProtoValue {
    case int(UInt64)
    case string(String)
    case bytes(Data)
    case message([UInt32: ProtoValue])
    case double(Double)
    case float(Float)
}

func decodeProtobufRaw(_ data: Data) -> [UInt32: ProtoValue] {
    var result: [UInt32: ProtoValue] = [:]
    let bytes = [UInt8](data)
    var index = 0
    
    func readVarint() -> (UInt64, Int) {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        var bytesRead = 0
        while index < bytes.count {
            let b = bytes[index]
            index += 1
            bytesRead += 1
            value |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 { break }
            shift += 7
        }
        return (value, bytesRead)
    }
    
    while index < bytes.count {
        let (tagOrLen, _) = readVarint()
        if tagOrLen == 0 { break }
        
        let fieldNumber = UInt32(tagOrLen >> 3)
        let wireType = tagOrLen & 0x07
        
        switch wireType {
        case 0: // Varint
            let (val, _) = readVarint()
            result[fieldNumber] = .int(val)
            
        case 2: // Length-delimited (String, Bytes, or Nested Message)
            let (length, _) = readVarint()
            let end = index + Int(length)
            if end <= bytes.count {
                let subData = data.subdata(in: index..<end)
                index = end
                
                // Try parsing as a nested message first, fallback to string or raw data
                if let nested = try? decodeNested(subData) {
                    result[fieldNumber] = .message(nested)
                } else if let str = String(data: subData, encoding: .utf8), !str.isEmpty {
                    result[fieldNumber] = .string(str)
                } else {
                    result[fieldNumber] = .bytes(subData)
                }
            }
            
        case 1: // 64-bit
            if index + 8 <= bytes.count {
                let subData = data.subdata(in: index..<(index + 8))
                let val = subData.withUnsafeBytes { $0.load(fromByteOffset: 0, as: Double.self) }
                result[fieldNumber] = .double(val)
                index += 8
            }
            
        case 5: // 32-bit
            if index + 4 <= bytes.count {
                let subData = data.subdata(in: index..<(index + 4))
                let val = subData.withUnsafeBytes { $0.load(fromByteOffset: 0, as: Float.self) }
                result[fieldNumber] = .float(val)
                index += 4
            }
            
        default:
            break // Skip unsupported wire types
        }
    }
    return result
}

func decodeNested(_ data: Data) throws -> [UInt32: ProtoValue] {
    let decoded = decodeProtobufRaw(data)
    if decoded.isEmpty { throw NSError(domain: "InvalidNested", code: -1) }
    return decoded
}



func decode_eeg(_ data: Data) -> [String: [Double]]{
    var local_data = [String: [Double]]()
    
    let bytes = [UInt8](data)
    
    // A truncated/malformed BLE packet (e.g. arriving right as the EEG link drops) previously
    // crashed with an out-of-range index here. Bail out to an empty result instead so callers
    // (EEGManager.decodePacket) can just skip the sample -- the device-disconnected UI handles
    // notifying the user, rather than the app crashing.
    guard bytes.count >= 92 else {
        return local_data
    }

    var eeg = [Double]()
    var sampleCounters = [Double]()

    // Serenibrain packets contain ten 7-byte sample blocks at offsets 12...81.
    // Each block is a signed little-endian 24-bit EEG value, two padding bytes,
    // then a little-endian global sample counter.
    for index in 0..<10 {
        let start = 12 + index * 7
        var raw = Int32(bytes[start])
            | (Int32(bytes[start + 1]) << 8)
            | (Int32(bytes[start + 2]) << 16)
        if raw >= 0x800000 {
            raw -= 0x1000000
        }
        eeg.append(Double(raw))

        let counter = UInt16(bytes[start + 5]) | (UInt16(bytes[start + 6]) << 8)
        sampleCounters.append(Double(counter))
    }
    local_data["eeg"]=eeg
    local_data["sampleCounter"] = sampleCounters
     
    var acc = [Double]()
    acc.append(Double(bytes[84]))
    acc.append(Double(bytes[85]))
    acc.append(Double(bytes[86]))
    acc.append(Double(bytes[87]))
    acc.append(Double(bytes[88]))
    acc.append(Double(bytes[89]))
    
    local_data["acc"]=acc
    
        
    return local_data
}

struct EEGSampleCounterTracker {
    private(set) var missingSamples = 0
    private(set) var duplicateSamples = 0
    private(set) var counterResets = 0
    private var previousCounter: UInt16?

    mutating func reset() {
        missingSamples = 0
        duplicateSamples = 0
        counterResets = 0
        previousCounter = nil
    }

    mutating func append(_ counters: [UInt16]) {
        for counter in counters {
            if let previousCounter {
                let distance = counter &- previousCounter
                if distance == 0 {
                    duplicateSamples += 1
                } else if distance == 1 {
                    // The counter advanced as expected, including its UInt16 wrap.
                } else if distance < 0x8000 {
                    missingSamples += Int(distance - 1)
                } else {
                    counterResets += 1
                }
            }
            previousCounter = counter
        }
    }
}
    
