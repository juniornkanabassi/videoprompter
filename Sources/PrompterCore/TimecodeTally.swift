import Foundation

/// Decides whether a camera is recording from the timecode it sends over HDMI. With the camera's
/// time code set to count up only while recording (Panasonic: Count Up "REC RUN"), the code stands
/// still between takes and runs during one; some cameras add it to HDMI only during a take, so it is
/// missing between takes. A code that runs and has never been seen standing still or missing (with the
/// picture there) is free running and says nothing about recording, so the tally stays off rather than lie.
public struct TimecodeTally: Equatable, Sendable {
  public enum State: String, Sendable { case noTimecode, freeRunning, standby, recording }

  /// Longer than this with no new frame report: the timecode has gone (cable, camera off, setting off).
  public static let lostAfter: TimeInterval = 1.5
  /// Standing still this long between frames means paused, not just the next frame (24p is 42 ms).
  public static let stillAfter: TimeInterval = 0.6
  /// Missing this long, with the picture there, means the camera only sends it during a take. Shorter
  /// gaps (a mode re-detect, one bad frame) say nothing.
  public static let missingAfter: TimeInterval = 1.0

  private var value: String?
  private var lastSeen: TimeInterval = -.infinity
  private var lastChange: TimeInterval = -.infinity
  /// Changes since the code (re)appeared: one value alone is not a running code.
  private var changes = 0
  private var seenStill = false
  /// The picture arrived without timecode for `missingAfter`: a code that then appears and runs is a take.
  private var seenMissing = false
  private var missingSince: TimeInterval?

  public init() {}

  /// One report from the capture card: the frame's timecode, or nil when it carries none.
  /// `signal` is false when the input has no picture at all (camera off or unplugged).
  public mutating func observe(_ timecode: String?, at time: TimeInterval, signal: Bool = true) {
    // No picture, or no report for a while (cable out, reader stopped): nothing earlier still holds.
    guard signal, time - lastSeen <= Self.lostAfter || lastSeen == -.infinity else { self = TimecodeTally(); if signal { record(timecode, time) }; return }
    record(timecode, time)
  }

  private mutating func record(_ timecode: String?, _ time: TimeInterval) {
    lastSeen = time
    guard let timecode else {
      // Briefly missing (a mode re-detect, one bad frame) keeps what was learnt; long enough means between takes.
      let since = missingSince ?? time
      missingSince = since
      if time - since >= Self.missingAfter { seenMissing = true }
      // A frame or two without it is a blip: the tally keeps its state rather than blink off.
      if time - since >= Self.stillAfter { value = nil; changes = 0 }
      return
    }
    // Back after missing long enough to have gone: start counting changes afresh.
    if let since = missingSince, time - since >= Self.stillAfter { value = nil; changes = 0 }
    missingSince = nil
    if timecode != value {
      if value != nil { changes += 1 }
      value = timecode; lastChange = time
    } else if time - lastChange >= Self.stillAfter {
      seenStill = true
    }
  }

  public func state(at time: TimeInterval) -> State {
    guard value != nil, time - lastSeen <= Self.lostAfter else { return .noTimecode }
    let running = changes > 0 && time - lastChange < Self.stillAfter
    if !running { return .standby }
    return seenStill || seenMissing ? .recording : .freeRunning
  }

  public var timecode: String? { value }
}
