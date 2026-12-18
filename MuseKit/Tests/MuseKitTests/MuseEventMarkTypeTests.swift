import XCTest
@testable import MuseKit

final class MuseEventMarkTypeTests: XCTestCase {
    func testFromBridgePayloadParsesEachKind() {
        XCTAssertEqual(MuseEventMarkType.fromBridgePayload(kind: nil, duration: nil), .plain)
        XCTAssertEqual(MuseEventMarkType.fromBridgePayload(kind: "start", duration: nil), .start)
        XCTAssertEqual(MuseEventMarkType.fromBridgePayload(kind: "end", duration: nil), .end)
        XCTAssertEqual(MuseEventMarkType.fromBridgePayload(kind: "duration", duration: 2.5), .duration(seconds: 2.5))
        XCTAssertEqual(MuseEventMarkType.fromBridgePayload(kind: "startMuse", duration: nil), .startAcquisition)
        XCTAssertEqual(MuseEventMarkType.fromBridgePayload(kind: "stopMuse", duration: nil), .stopAcquisition)
        XCTAssertEqual(MuseEventMarkType.fromBridgePayload(kind: "somethingUnknown", duration: nil), .plain)
    }

    func testLogDescriptionsMatchExpectedEventsTSVStrings() {
        XCTAssertEqual(MuseEventMarkType.plain.logDescription, "")
        XCTAssertEqual(MuseEventMarkType.start.logDescription, "start")
        XCTAssertEqual(MuseEventMarkType.end.logDescription, "end")
        XCTAssertEqual(MuseEventMarkType.duration(seconds: 1.5).logDescription, "duration=1.5")
        XCTAssertEqual(MuseEventMarkType.startAcquisition.logDescription, "startMuse")
        XCTAssertEqual(MuseEventMarkType.stopAcquisition.logDescription, "stopMuse")
    }
}
