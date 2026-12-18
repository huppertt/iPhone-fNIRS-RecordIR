import Foundation

public struct MendiBatteryStatus: Equatable, Sendable {
    public let millivolts: UInt32
    public let isCharging: Bool
    public let isUSBConnected: Bool

    // Mendi's voltage-based gauge: 3.60 V empty, 4.10 V full.
    public var percent: Int {
        min(max(Int(((Double(millivolts) - 3_600) / 5).rounded()), 0), 100)
    }

    init(decoding data: Data) throws {
        let bytes = Array(data)
        var index = 0
        var voltage: UInt32?
        var charging = false
        var usb = false

        func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for offset in 0..<10 {
                guard index < bytes.count else { throw DecodingError.malformedPacket }
                let byte = bytes[index]
                index += 1
                guard offset < 9 || byte <= 1 else { throw DecodingError.malformedPacket }
                value |= UInt64(byte & 0x7f) << (offset * 7)
                if byte & 0x80 == 0 { return value }
            }
            throw DecodingError.malformedPacket
        }

        func skip(_ count: Int) throws {
            guard count <= bytes.count - index else { throw DecodingError.malformedPacket }
            index += count
        }

        while index < bytes.count {
            let tag = try varint()
            let field = tag >> 3
            let wireType = tag & 7
            guard field > 0, field <= 0x1fff_ffff else { throw DecodingError.malformedPacket }
            if (1...3).contains(field) {
                guard wireType == 0 else { throw DecodingError.malformedPacket }
                let value = try varint()
                switch field {
                case 1:
                    guard let millivolts = UInt32(exactly: value), millivolts > 0 else {
                        throw DecodingError.missingVoltage
                    }
                    voltage = millivolts
                case 2: charging = value != 0
                default: usb = value != 0
                }
            } else {
                switch wireType {
                case 0: _ = try varint()
                case 1: try skip(8)
                case 2:
                    guard let count = Int(exactly: try varint()) else { throw DecodingError.malformedPacket }
                    try skip(count)
                case 5: try skip(4)
                default: throw DecodingError.malformedPacket
                }
            }
        }
        guard let voltage else { throw DecodingError.missingVoltage }
        millivolts = voltage
        isCharging = charging
        isUSBConnected = usb
    }

    enum DecodingError: Error {
        case malformedPacket
        case missingVoltage
    }
}
