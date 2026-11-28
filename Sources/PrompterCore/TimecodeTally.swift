import Foundation

/// Decides whether a camera is recording from the timecode it sends over HDMI. With the camera's
/// time code set to count up only while recording (Panasonic: Count Up "REC RUN"), the code stands
/// still between takes and runs during one. A code that runs and has never been seen standing still
/// is free running and says nothing about recording, so the tally stays off rather than lie.
public struct TimecodeTally: Equatable, Sendable {
  public enum State: String, Sendable { case noTimecode, freeRunning, standby, recording }

  /// Longer than this with no new frame report: the timecode has gone (cable, camera off, setting off).
  public static let lostAfter: TimeInterval = 1.5
  /// Standing still this long between frames means paused, not just the next frame (24p is 42 ms).
  public static let stillAfter: TimeInterval = 0.6

  private var value: String?
  private var lastSeen: TimeInterval = -.infinity
  private var lastChange: TimeInterval = -.infinity
  private var seenStill = false

  public init() {}

  /// One report from the capture card: the frame's timecode, or nil when it carries none.
  public mutating func observe(_ timecode: String?, at time: TimeInterval) {
    guard let timecode else { self = TimecodeTally(); return }
    if time - lastSeen > Self.lostAfter { seenStill = false; lastChange = time } // back after a gap: start afresh
    if timecode != value {
      value = timecode; lastChange = time
    } else if time - lastChange >= Self.stillAfter {
      seenStill = true
    }
    lastSeen = time
  }

  public func state(at time: TimeInterval) -> State {
    guard value != nil, time - lastSeen <= Self.lostAfter else { return .noTimecode }
    let running = time - lastChange < Self.stillAfter
    if !running { return .standby }
    return seenStill ? .recording : .freeRunning
  }

  public var timecode: String? { value }
}
