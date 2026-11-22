import SwiftUI
import XCTest
@testable import VideoPrompter

@MainActor final class LumixTallyTests: XCTestCase {
  func testTallyOnlyWhileRecordingAndElapsedFormat() throws {
    XCTAssertEqual(LumixTallyOverlay.elapsed(since: Date(timeIntervalSince1970: 0), now: Date(timeIntervalSince1970: 75)), "1:15")
    XCTAssertEqual(LumixTallyOverlay.elapsed(since: Date(timeIntervalSince1970: 0), now: Date(timeIntervalSince1970: 3725)), "1:02:05")
    XCTAssertEqual(LumixTallyOverlay.elapsed(since: nil, now: Date()), "0:00")
    let lumix = LumixCamera()
    XCTAssertFalse(LumixCamera.mayBrowse, "tests must never open a real camera")
    let idle = ImageRenderer(content: LumixTallyOverlay(lumix: lumix).frame(width: 320, height: 180)).nsImage
    lumix.record = .recording; lumix.recordingSince = Date().addingTimeInterval(-75)
    let view = ZStack { Color.black; LumixTallyOverlay(lumix: lumix) }.frame(width: 960, height: 540)
    let renderer = ImageRenderer(content: view)
    let image = try XCTUnwrap(renderer.cgImage)
    // The frame's corner is red only while recording.
    let rep = NSBitmapImageRep(cgImage: image)
    let corner = try XCTUnwrap(rep.colorAt(x: 2, y: 2)?.usingColorSpace(.sRGB))
    XCTAssertGreaterThan(corner.redComponent, 0.8); XCTAssertLessThan(corner.greenComponent, 0.45)
    XCTAssertNil(idle?.cgImage(forProposedRect: nil, context: nil, hints: nil).flatMap { NSBitmapImageRep(cgImage: $0).colorAt(x: 2, y: 2) }.flatMap { $0.alphaComponent > 0.1 ? $0 : nil })
    if let out = ProcessInfo.processInfo.environment["LUMIX_TALLY_PNG"] { try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out)) }
  }
}
