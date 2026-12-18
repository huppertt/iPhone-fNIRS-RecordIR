import XCTest
@testable import MendiSereniBrainKit

final class MendiBatteryTests: XCTestCase {
    func testLiveMendiPacketMatchesCommercialApp() throws {
        let status = try MendiBatteryStatus(decoding: Data([0x08, 0xcb, 0x1c]))
        XCTAssertEqual(status.millivolts, 3_659)
        XCTAssertEqual(status.percent, 12)
        XCTAssertFalse(status.isCharging)
        XCTAssertFalse(status.isUSBConnected)
    }

    func testChargingAndUSBFlags() throws {
        let status = try MendiBatteryStatus(decoding: Data([0x08, 0xcb, 0x1c, 0x10, 0x01, 0x18, 0x01]))
        XCTAssertEqual(status.percent, 12)
        XCTAssertTrue(status.isCharging)
        XCTAssertTrue(status.isUSBConnected)
    }

    func testGaugeBoundsAndRounding() throws {
        for (voltage, percent) in [(3_500, 0), (3_600, 0), (3_659, 12), (3_850, 50), (4_100, 100), (4_200, 100)] {
            let packet = Data([0x08, UInt8(voltage & 0x7f) | 0x80, UInt8(voltage >> 7)])
            XCTAssertEqual(try MendiBatteryStatus(decoding: packet).percent, percent)
        }
    }

    func testRejectsMissingVoltageAndMalformedPackets() {
        let packets: [[UInt8]] = [
            [], [0x10, 0x01], [0x08, 0], [0x08], [0x08, 0x80],
            [0], [0x0d, 0, 0, 0, 0], [0x22, 0xff], [0x25, 0],
            [0x08] + Array(repeating: 0xff, count: 10),
            [0x08, 0x80, 0x80, 0x80, 0x80, 0x10]
        ]
        for packet in packets {
            XCTAssertThrowsError(try MendiBatteryStatus(decoding: Data(packet)), "\(packet)")
        }
    }

    func testSkipsUnknownFieldsWithoutLosingBatteryStatus() throws {
        let status = try MendiBatteryStatus(decoding: Data([
            0x20, 0x01,
            0x29, 0, 0, 0, 0, 0, 0, 0, 0,
            0x32, 0x02, 0xaa, 0xbb,
            0x3d, 0, 0, 0, 0,
            0x08, 0xcb, 0x1c
        ]))
        XCTAssertEqual(status.percent, 12)
    }
}
