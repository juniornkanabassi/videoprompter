import XCTest
import PrompterCore

/// Bytes captured from a DC-S1M2ES over USB on 22 Nov 2026.
final class LumixProtocolTests: XCTestCase {
  private func hex(_ text: String) -> Data { Data(text.split(separator: " ").map { UInt8($0, radix: 16)! }) }

  func testCommandContainer() {
    XCTAssertEqual([UInt8](LumixPTP.command(0x940C, [LumixPTP.recordStart], transaction: 7)),
                   [0x10, 0, 0, 0, 1, 0, 0x0C, 0x94, 7, 0, 0, 0, 0x11, 0, 0, 0x07])
  }

  func testRecordingStateReply() {
    XCTAssertEqual(LumixPTP.properties(hex("13 00 00 12 02 00 00 00 01 00"))[LumixPTP.recordingState], 1)
    XCTAssertEqual(LumixPTP.properties(hex("13 00 00 12 02 00 00 00 00 00"))[LumixPTP.recordingState], 0)
  }

  func testGroupReplyAndLabels() {
    let iso = LumixPTP.properties(hex("21 00 00 02 04 00 00 00 80 02 00 00 22 00 00 02 04 00 00 00 00 00 00 00 25 00 00 02 02 00 00 00 ff ff"))
    XCTAssertEqual(iso[0x0200_0021].map { LumixPTP.label(.iso, $0) }, "640")
    let shutter = LumixPTP.properties(hex("31 00 00 02 04 00 00 00 60 ea 00 00 32 00 00 02 08 00 00 00 60 ea 00 80 00 12 7a 00 34 00 00 02 02 00 00 00 e0 2e"))
    XCTAssertEqual(shutter[0x0200_0031].map { LumixPTP.label(.shutter, $0) }, "1/60")
    XCTAssertNil(shutter[0x0200_0032], "an 8-byte value is skipped, not misread")
    XCTAssertEqual(shutter[0x0200_0034], 0x2EE0)
    let iris = LumixPTP.properties(hex("41 00 00 02 02 00 00 00 12 00 42 00 00 02 04 00 00 00 12 00 a0 00"))
    XCTAssertEqual(iris[0x0200_0041].map { LumixPTP.label(.aperture, $0) }, "f/1.8")
    XCTAssertEqual(LumixPTP.label(.shutter, 0x8000_EA60), "60\"")
    XCTAssertEqual(LumixPTP.label(.shutter, 0x514), "1/1.3")
    XCTAssertEqual(LumixPTP.label(.aperture, 0xA0), "f/16")
    XCTAssertEqual(LumixPTP.label(.kelvin, 5600), "5600K")
    XCTAssertEqual(LumixPTP.label(.iso, 0xFFFF_FFFF), "Auto")
  }

  func testTruncatedReplyStopsCleanly() {
    XCTAssertTrue(LumixPTP.properties(hex("13 00 00 12 04 00 00 00 01")).isEmpty)
    XCTAssertNil(LumixPTP.allowedValues(hex("21 00 00 02 14 00 00 00"), valueSize: 4))
  }

  func testAllowedISOList() throws {
    let reply = hex("21 00 00 02 14 00 00 00 14 00 00 00 01 00 01 00 00 00 00 00 01 00 00 00 b8 00 00 00 21 00 00 02 14 00 00 00 14 00 00 00 01 00 01 00 00 00 00 00 01 00 00 00 9c 00 00 00 01 00 00 00 94 00 00 00 00 00 00 00 01 00 01 00 00 00 00 00 01 00 00 00 06 00 00 00 02 00 00 00 80 02 00 00 1d 00 00 00 ff ff ff ff 64 00 00 00 7d 00 00 00 a0 00 00 00 c8 00 00 00 fa 00 00 00 40 01 00 00 90 01 00 00 f4 01 00 00 80 02 00 00 20 03 00 00 e8 03 00 00 e2 04 00 00 40 06 00 00 d0 07 00 00 c4 09 00 00 80 0c 00 00 a0 0f 00 00 88 13 00 00 00 19 00 00 40 1f 00 00 10 27 00 00 00 32 00 00 80 3e 00 00 20 4e 00 00 00 64 00 00 00 7d 00 00 40 9c 00 00 00 c8 00 00")
    let list = try XCTUnwrap(LumixPTP.allowedValues(reply, valueSize: 4))
    XCTAssertEqual(list.current, 640)
    XCTAssertEqual(list.values.count, 29)
    XCTAssertEqual(list.values.first, 0xFFFF_FFFF)
    XCTAssertEqual(list.values.last, 51200)
  }

  func testAllowedIrisListTwoByte() throws {
    let reply = hex("41 00 00 02 14 00 00 00 14 00 00 00 01 00 01 00 00 00 00 00 01 00 00 00 f4 00 00 00 41 00 00 02 14 00 00 00 14 00 00 00 01 00 01 00 00 00 00 00 01 00 00 00 d8 00 00 00 01 00 00 00 d0 00 00 00 00 00 00 00 01 00 01 00 00 00 00 00 01 00 00 00 04 00 00 00 02 00 00 00 12 00 03 00 00 00 a0 00 96 00 12 00")
    let list = try XCTUnwrap(LumixPTP.allowedValues(reply, valueSize: 2))
    XCTAssertEqual(list.current, 18)
    XCTAssertEqual(list.values, [160, 150, 18])
  }

  func testSetPayload() {
    XCTAssertEqual([UInt8](LumixPTP.setPayload(.iso, value: 800)), [0x21, 0, 0, 0x02, 4, 0, 0, 0, 0x20, 0x03, 0, 0])
    XCTAssertEqual([UInt8](LumixPTP.setPayload(.kelvin, value: 5600)), [0x52, 0, 0, 0x02, 2, 0, 0, 0, 0xE0, 0x15])
  }

  func testEventCode() {
    XCTAssertEqual(LumixPTP.eventCode(hex("10 00 00 00 04 00 02 c1 ff ff ff ff 10 02 00 02")), LumixPTP.propertyChangedEvent)
    XCTAssertEqual(LumixPTP.eventCode(hex("10 00 00 00 04 00 07 c1 ff ff ff ff 10 00 00 12")), LumixPTP.statusChangedEvent)
  }

  func testResponseCode() {
    XCTAssertEqual(LumixPTP.responseCode(hex("0c 00 00 00 03 00 01 20 05 00 00 00")), LumixPTP.ok)
    XCTAssertEqual(LumixPTP.responseCode(hex("0c 00 00 00 03 00 02 20 07 00 00 00")), 0x2002)
  }
}
