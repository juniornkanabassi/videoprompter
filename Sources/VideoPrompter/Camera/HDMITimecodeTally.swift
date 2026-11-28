import Foundation
import AVFoundation
import DeckLinkTimecode
import PrompterCore

/// The REC tally without a USB cable: reads the timecode the camera sends over HDMI into a DeckLink.
/// Needs the camera's time code to count up only while recording (LUMIX: Count Up "REC RUN") and its
/// HDMI time code output on. A DeckLink input serves one client at a time, so this reads only the one
/// input named in the `lumixHDMITimecodeInput` setting (off when unset), never in a headless launch, and
/// lets go whenever the app's own camera picture uses that input. While it reads, other apps (OBS) cannot.
@MainActor final class HDMITimecodeTally: ObservableObject {
  static let shared = HDMITimecodeTally()
  static let inputKey = "lumixHDMITimecodeInput"

  @Published private(set) var isRecording = false
  @Published private(set) var recordingSince: Date?
  @Published private(set) var state: TimecodeTally.State = .noTimecode

  private var tally = TimecodeTally()
  private var appUses: String?
  /// The camera picker's live thumbnail, a second AVFoundation session of its own.
  private var pickerUses: String?
  /// The input actually open, which can differ from the setting after it changes.
  private var opened: String?
  private var reading: Bool { opened != nil }
  /// Bumped on every open: reports still queued from an input just closed are dropped, not credited to the next.
  private var session = 0
  private var lastAttempt: TimeInterval = -.infinity
  private var timer: Timer?
  private var note = "off"

  /// Tests never open a capture card; agent copies only with VIDEOPROMPTER_DECKLINK_TC=1, for a hardware check.
  static var mayOpen: Bool {
    NSClassFromString("XCTestCase") == nil && (!AgentMode.isOn || ProcessInfo.processInfo.environment["VIDEOPROMPTER_DECKLINK_TC"] == "1")
  }

  /// The configured DeckLink input name, for example "Cam A"; nil means the HDMI tally is off.
  var configuredInput: String? {
    let name = UserDefaults.standard.string(forKey: Self.inputKey)?.trimmingCharacters(in: .whitespaces)
    return name?.isEmpty == false ? name : nil
  }

  func start() {
    guard timer == nil, Self.mayOpen else { return }
    timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in MainActor.assumeIsolated { HDMITimecodeTally.shared.tick() } }
  }

  /// The app's camera picture is about to use `deviceName` (an AVFoundation name such as "Blackmagic Cam A"),
  /// or nil when it shows nothing. Called before the picture's session starts, so the input is free in time.
  func appCamera(_ deviceName: String?) {
    appUses = deviceName.map(Self.deckLinkName)
    yieldIfNeeded()
  }

  /// The camera picker is about to preview `deviceName` in its own session, or has stopped (nil).
  func pickerCamera(_ deviceName: String?) {
    pickerUses = deviceName.map(Self.deckLinkName)
    yieldIfNeeded()
  }

  private var blocked: Set<String> { Set([appUses, pickerUses].compactMap { $0 }) }

  private func yieldIfNeeded() {
    if let opened, blocked.contains(opened) { close("left for the app's camera picture") }
  }

  /// AVFoundation calls a DeckLink input "Blackmagic Cam A"; the DeckLink driver calls it "Cam A".
  static func deckLinkName(_ deviceName: String) -> String {
    deviceName.hasPrefix("Blackmagic ") ? String(deviceName.dropFirst("Blackmagic ".count)) : deviceName
  }

  private func tick() {
    let now = ProcessInfo.processInfo.systemUptime
    let wanted = Headless.shared.active ? nil : configuredInput
    if let opened, opened != wanted { close(wanted == nil ? "off" : "setting changed") }
    yieldIfNeeded()
    // Busy (OBS has it) or missing: try again every 5 s; an attempt on a busy input changes nothing.
    if !reading, let wanted, !blocked.contains(wanted), now - lastAttempt > 5 {
      lastAttempt = now
      session += 1
      let context = UnsafeMutableRawPointer(bitPattern: session)
      let result = wanted.withCString { dltc_start($0, hdmiTimecodeReport, context) }
      opened = result == 1 ? wanted : nil
      note = result == 1 ? "reading" : result < 0 ? "Blackmagic Desktop Video is not installed" : "\(wanted) is busy or missing"
    }
    let next = reading ? tally.state(at: now) : .noTimecode
    if state != next { state = next }
    let recording = next == .recording
    if recording != isRecording { isRecording = recording; recordingSince = recording ? Date() : nil }
  }

  private func close(_ why: String) {
    dltc_stop()
    opened = nil; tally = TimecodeTally(); note = why
  }

  fileprivate func report(session from: Int, timecode: String?, signal: Bool, at time: TimeInterval) {
    guard reading, from == session else { return }
    tally.observe(timecode, at: time, signal: signal)
  }

  var status: [String: Any] {
    var result: [String: Any] = ["state": state.rawValue, "recording": isRecording, "reading": reading, "note": note]
    result["input"] = configuredInput as Any? ?? NSNull()
    if let code = tally.timecode { result["timecode"] = code }
    return result
  }
}

/// From a DeckLink thread: hop to the main actor with the time the frame arrived.
private func hdmiTimecodeReport(_ context: UnsafeMutableRawPointer?, _ input: UnsafePointer<CChar>?, _ timecode: UnsafePointer<CChar>?, _ signal: Int32) {
  let code = timecode.map { String(cString: $0) }, picture = signal != 0, session = Int(bitPattern: context)
  let time = ProcessInfo.processInfo.systemUptime
  Task { @MainActor in HDMITimecodeTally.shared.report(session: session, timecode: code, signal: picture, at: time) }
}
