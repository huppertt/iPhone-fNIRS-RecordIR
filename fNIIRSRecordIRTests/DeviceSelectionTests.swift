import XCTest
@testable import fNIIRSRecordIR

final class DeviceSelectionTests: XCTestCase {
    func testBrainRecorderOptionsRequireCombinedChoiceWhenBothBoardsArePresent() {
        XCTAssertEqual(mendiDeviceOptions(mendiDetected: false, sereniBrainDetected: false), [])
        XCTAssertEqual(mendiDeviceOptions(mendiDetected: true, sereniBrainDetected: false), [.mendiNIRS])
        XCTAssertEqual(mendiDeviceOptions(mendiDetected: false, sereniBrainDetected: true), [.mendiEEG])
        XCTAssertEqual(mendiDeviceOptions(mendiDetected: true, sereniBrainDetected: true), [.mendiSereniBrain])
    }

    func testBrainRecorderOptionsUseRequestedBranding() {
        XCTAssertEqual(CaptureDevice.mendiNIRS.title, "Brain Recorder (NIRS ONLY)")
        XCTAssertEqual(CaptureDevice.mendiEEG.title, "Brain Recorder (EEG ONLY)")
        XCTAssertEqual(CaptureDevice.mendiSereniBrain.title, "Brain Recorder (NIRS-EEG)")
    }
}
