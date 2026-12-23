import CoreAudio
import XCTest
@testable import VibeVoiceOSS

final class AudioInputDeviceTests: XCTestCase {
    private let bluetooth = AudioInputDevice(id: 10, uid: "bt-uid", name: "1MORE SonoFlow")
    private let usb = AudioInputDevice(id: 20, uid: "usb-uid:2", name: "AB13X USB Audio")

    func testEmptyUIDSelectsSystemDefault() {
        let selected = AudioInputDevices.selectDevice(
            from: [bluetooth, usb],
            uid: "",
            preferredName: "AB13X USB Audio",
            defaultID: bluetooth.id
        )
        XCTAssertEqual(selected?.uid, bluetooth.uid)
    }

    func testExactUIDMatchWinsOverName() {
        let usbOtherPort = AudioInputDevice(id: 21, uid: "usb-uid:4", name: "AB13X USB Audio")
        let selected = AudioInputDevices.selectDevice(
            from: [usb, usbOtherPort],
            uid: usbOtherPort.uid,
            preferredName: "AB13X USB Audio",
            defaultID: usb.id
        )
        XCTAssertEqual(selected?.id, usbOtherPort.id)
    }

    func testChangedUSBPortFallsBackToUniquePreferredName() {
        let usbReplugged = AudioInputDevice(id: 25, uid: "usb-uid:4", name: "AB13X USB Audio")
        let selected = AudioInputDevices.selectDevice(
            from: [bluetooth, usbReplugged],
            uid: "usb-uid:2",
            preferredName: "AB13X USB Audio",
            defaultID: bluetooth.id
        )
        XCTAssertEqual(selected?.id, usbReplugged.id)
    }

    func testAmbiguousDuplicateNamesDoNotGuess() {
        let usbA = AudioInputDevice(id: 30, uid: "usb-a", name: "USB Mic")
        let usbB = AudioInputDevice(id: 31, uid: "usb-b", name: "USB Mic")
        let selected = AudioInputDevices.selectDevice(
            from: [bluetooth, usbA, usbB],
            uid: "missing-uid",
            preferredName: "USB Mic",
            defaultID: bluetooth.id
        )
        XCTAssertNil(selected)
    }

    func testUnpluggedExplicitBoundDeviceNeverFallsBackToSystemDefault() {
        let selected = AudioInputDevices.selectDevice(
            from: [bluetooth],
            uid: "usb-uid:2",
            preferredName: "AB13X USB Audio",
            defaultID: bluetooth.id
        )
        XCTAssertNil(selected)
    }
}
