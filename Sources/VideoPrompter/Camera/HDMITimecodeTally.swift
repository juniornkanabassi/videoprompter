import Foundation
import AVFoundation
import DeckLinkTimecode
import PrompterCore

/// The REC tally without a USB cable: reads the timecode the camera sends over HDMI into a DeckLink.
/// Needs the camera's time code to count up only while recording (LUMIX: Count Up "REC RUN") and its
/// HDMI time code output on. A DeckLink input serves one client at a time, so this never holds the
/// input the app's own camera picture uses: it lets go before the picture starts and takes the rest.
@MainActor final class HDMITimecodeTally: ObservableObject {
  static let shared = HDMITimecodeTally()

  @Published private(set) var isRecording = false
  @Published private(set) var recordingSince: Date?
  /// For `status`: which input carries timecode, its last value and what it means.
  @Published private(set) var input: String?
  @Published private(set) var state: TimecodeTally.State = .noTimecode

  private var tallies: [String: TimecodeTally] = [:]
  private var excluded: [String] = []
  private var running = false
  private var started = false
  private var timer: Timer?

  /// Tests never open a capture card; agent copies only with VIDEOPROMPTER_DECKLINK_TC=1, for a hardware check.
  static var mayOpen: Bool {
    NSClassFromString("XCTestCase") == nil && (!AgentMode.isOn || ProcessInfo.processInfo.environment["VIDEOPROMPTER_DECKLINK_TC"] == "1")
  }

  func start() {
    guard !started, Self.mayOpen else { return }
    started = true
    open()
    timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in MainActor.assumeIsolated { HDMITimecodeTally.shared.evaluate() } }
  }

  /// The app's camera picture is about to use `deviceName` (an AVFoundation name such as "Blackmagic Cam A"),
  /// or nil when it shows nothing. Called before the picture's session starts, so the input is free in time.
  func appCamera(_ deviceName: String?) {
    let names = deviceName.map { [Self.deckLinkName($0)] } ?? []
    guard names != excluded else { return }
    excluded = names // remembered even before start(), so the first open already leaves it alone
    if started { open() }
  }

  /// AVFoundation calls a DeckLink input "Blackmagic Cam A"; the DeckLink driver calls it "Cam A".
  static func deckLinkName(_ deviceName: String) -> String {
    deviceName.hasPrefix("Blackmagic ") ? String(deviceName.dropFirst("Blackmagic ".count)) : deviceName
  }

  private func open() {
    dltc_stop()
    tallies = [:]
    var cStrings = excluded.map { strdup($0) }
    defer { cStrings.forEach { free($0) } }
    let opened = cStrings.withUnsafeMutableBufferPointer { buffer -> Int32 in
      buffer.withMemoryRebound(to: UnsafePointer<CChar>?.self) { dltc_start($0.baseAddress, Int32($0.count), hdmiTimecodeReport, nil) }
    }
    running = opened > 0
    if opened < 0 { NSLog("HDMI tally: Blackmagic Desktop Video is not installed") }
    evaluate()
  }

  fileprivate func report(input: String, timecode: String?, signal: Bool, at time: TimeInterval) {
    tallies[input, default: TimecodeTally()].observe(timecode, at: time, signal: signal)
  }

  /// The tally follows the input that says the most: recording beats standby beats free running.
  private func evaluate() {
    let now = ProcessInfo.processInfo.systemUptime
    let ranked: [TimecodeTally.State] = [.recording, .standby, .freeRunning]
    let best = tallies.map { (name: $0.key, state: $0.value.state(at: now)) }
      .filter { ranked.contains($0.state) }
      .min { ranked.firstIndex(of: $0.state)! < ranked.firstIndex(of: $1.state)! }
    let next = best?.state ?? .noTimecode
    if input != best?.name { input = best?.name }
    if state != next { state = next }
    let recording = next == .recording
    if recording != isRecording {
      isRecording = recording
      recordingSince = recording ? Date() : nil
    }
  }

  var status: [String: Any] {
    var result: [String: Any] = ["state": state.rawValue, "recording": isRecording, "reading": running]
    if let input { result["input"] = input }
    if let input, let code = tallies[input]?.timecode { result["timecode"] = code }
    if !excluded.isEmpty { result["leftForTheAppCamera"] = excluded }
    return result
  }
}

/// From a DeckLink thread: hop to the main actor with the time the frame arrived.
private func hdmiTimecodeReport(_ context: UnsafeMutableRawPointer?, _ input: UnsafePointer<CChar>?, _ timecode: UnsafePointer<CChar>?, _ signal: Int32) {
  guard let input else { return }
  let name = String(cString: input), code = timecode.map { String(cString: $0) }, picture = signal != 0
  let time = ProcessInfo.processInfo.systemUptime
  Task { @MainActor in HDMITimecodeTally.shared.report(input: name, timecode: code, signal: picture, at: time) }
}
