import XCTest
import PrompterCore

/// Synthetic HDMI timecode reports, as the DeckLink reader sends them: every frame while the code
/// changes, every 0.25 s while it stands still.
final class TimecodeTallyTests: XCTestCase {
  private func frames(_ tally: inout TimecodeTally, from start: TimeInterval, seconds: Double, firstFrame: Int) -> TimeInterval {
    var t = start, frame = firstFrame
    while t < start + seconds { tally.observe(String(format: "00:00:%02d:%02d", frame / 30 % 60, frame % 30), at: t); frame += 1; t += 1.0 / 30 }
    return t
  }
  private func still(_ tally: inout TimecodeTally, _ code: String, from start: TimeInterval, seconds: Double) -> TimeInterval {
    var t = start
    while t < start + seconds { tally.observe(code, at: t); t += 0.25 }
    return t
  }

  func testRecRunTakeShowsRecordingOnlyWhileRunning() {
    var tally = TimecodeTally()
    var t = still(&tally, "00:00:10:00", from: 0, seconds: 2)
    XCTAssertEqual(tally.state(at: t), .standby)
    t = frames(&tally, from: t, seconds: 2, firstFrame: 300)
    XCTAssertEqual(tally.state(at: t), .recording)
    t = still(&tally, tally.timecode!, from: t, seconds: 1)
    XCTAssertEqual(tally.state(at: t), .standby, "stopped: the code stands still again")
  }

  func testFreeRunNeverClaimsRecording() {
    var tally = TimecodeTally()
    let t = frames(&tally, from: 0, seconds: 10, firstFrame: 0)
    XCTAssertEqual(tally.state(at: t), .freeRunning)
  }

  func testNoTimecodeOrSilenceShowsNothing() {
    var tally = TimecodeTally()
    XCTAssertEqual(tally.state(at: 0), .noTimecode)
    var t = still(&tally, "00:00:01:00", from: 0, seconds: 1)
    t = frames(&tally, from: t, seconds: 1, firstFrame: 30)
    XCTAssertEqual(tally.state(at: t), .recording)
    XCTAssertEqual(tally.state(at: t + 2), .noTimecode, "reports stopped arriving (cable out): no stale REC")
    tally.observe(nil, at: t + 0.1)
    XCTAssertEqual(tally.state(at: t + 0.1), .recording, "one frame without timecode is a blip, REC does not blink")
    tally.observe(nil, at: t + 0.8)
    XCTAssertEqual(tally.state(at: t + 0.8), .noTimecode, "missing for longer: the code has gone")
    tally.observe("00:00:05:00", at: t + 0.2, signal: false)
    XCTAssertEqual(tally.state(at: t + 0.2), .noTimecode, "no picture: nothing is known")
  }

  func testCodeThatAppearsOnlyDuringATakeIsRecording() {
    var tally = TimecodeTally()
    var t: TimeInterval = 0
    while t < 1.5 { tally.observe(nil, at: t); t += 0.25 } // picture, no timecode: between takes
    t = frames(&tally, from: t, seconds: 2, firstFrame: 0)
    XCTAssertEqual(tally.state(at: t), .recording)
    tally.observe(nil, at: t); tally.observe(nil, at: t + 0.7)
    XCTAssertEqual(tally.state(at: t + 0.7), .noTimecode, "take over: the code disappears and so does REC")
  }

  func testOneFrameWithoutTimecodeDoesNotTurnFreeRunIntoATake() {
    var tally = TimecodeTally()
    var t = frames(&tally, from: 0, seconds: 2, firstFrame: 0)
    tally.observe(nil, at: t) // a single dropped or re-detected frame
    t = frames(&tally, from: t + 1.0 / 30, seconds: 3, firstFrame: 61)
    XCTAssertEqual(tally.state(at: t), .freeRunning)
  }

  func testOneMissingFrameDuringATakeKeepsREC() {
    var tally = TimecodeTally()
    var t = still(&tally, "00:00:01:00", from: 0, seconds: 1)
    t = frames(&tally, from: t, seconds: 1, firstFrame: 30)
    tally.observe(nil, at: t)
    XCTAssertEqual(tally.state(at: t + 1.0 / 60), .recording, "no blink during the missing frame")
    t = frames(&tally, from: t + 1.0 / 30, seconds: 1, firstFrame: 61)
    XCTAssertEqual(tally.state(at: t), .recording)
  }

  func testCodeThatReturnsStandingStillIsNotATake() {
    var tally = TimecodeTally()
    var t: TimeInterval = 0
    while t < 1.5 { tally.observe(nil, at: t); t += 0.25 }
    t = still(&tally, "00:10:00:00", from: t, seconds: 1)
    XCTAssertEqual(tally.state(at: t), .standby)
  }

  func testSilenceDoesNotCountAsMissing() {
    var tally = TimecodeTally()
    tally.observe(nil, at: 0)
    tally.observe(nil, at: 5) // nothing reported in between: the reader was not running
    let t = frames(&tally, from: 5.1, seconds: 2, firstFrame: 0)
    XCTAssertEqual(tally.state(at: t), .freeRunning)
  }

  func testOneNewValueAfterAGapIsNotRunning() {
    var tally = TimecodeTally()
    var t = still(&tally, "00:00:01:00", from: 0, seconds: 1)
    t = frames(&tally, from: t, seconds: 1, firstFrame: 30)
    tally.observe(nil, at: t)
    tally.observe("00:00:09:00", at: t + 0.7) // one value after the code was gone for 0.7 s
    XCTAssertEqual(tally.state(at: t + 0.7), .standby)
  }

  func testCameraSwitchedOnWithFreeRunIsNotATake() {
    var tally = TimecodeTally()
    tally.observe(nil, at: 0, signal: false) // no picture yet
    let t = frames(&tally, from: 0.1, seconds: 3, firstFrame: 0)
    XCTAssertEqual(tally.state(at: t), .freeRunning)
  }

  func testAfterAGapRunningCodeMustBeSeenStillAgain() {
    var tally = TimecodeTally()
    var t = still(&tally, "00:00:01:00", from: 0, seconds: 1)
    t = frames(&tally, from: t + 3, seconds: 1, firstFrame: 30) // back after 3 s, already running
    XCTAssertEqual(tally.state(at: t), .freeRunning, "cannot tell a take from free run until it stands still once")
  }
}
