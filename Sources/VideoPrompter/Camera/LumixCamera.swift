import Foundation
@preconcurrency import ImageCaptureCore
import PrompterCore

/// A Panasonic LUMIX on USB-C in "PC (Tether)" mode: records to its own card, reports when it is
/// recording (the prompter's tally) and takes ISO, shutter, iris and white balance changes.
/// Talks Panasonic's vendor PTP through macOS's own camera service, so no driver or SDK is needed.
@MainActor final class LumixCamera: NSObject, ObservableObject {
  static let shared = LumixCamera()

  enum RecordState: Equatable { case standby, recording, busy(UInt32) }
  @Published private(set) var name: String?
  // Settable inside the module so tests can draw the tally without a camera.
  @Published var record: RecordState = .standby
  @Published var recordingSince: Date?
  @Published private(set) var values: [LumixPTP.Setting: UInt32] = [:]
  @Published private(set) var choices: [LumixPTP.Setting: [UInt32]] = [:]
  @Published private(set) var movieSecondsLeft: UInt32?
  @Published private(set) var lastError: String?
  /// A start or stop is on its way to the camera.
  @Published private(set) var isSwitching = false
  var isConnected: Bool { name != nil }
  var isRecording: Bool { record == .recording }

  private let browser = ICDeviceBrowser()
  private var device: ICCameraDevice?
  private var sessionOpen = false
  private var transaction: UInt32 = 1
  private var pollTask: Task<Void, Never>?
  private var started = false
  /// Bumped whenever the session opens or is lost, so work queued for an old session never runs on a new one.
  private var generation = 0
  private var failedPolls = 0
  private var choicesStale = false

  /// Tests never touch a real camera. Agent copies only with VIDEOPROMPTER_LUMIX=1, for a hardware check.
  static var mayBrowse: Bool {
    NSClassFromString("XCTestCase") == nil && (!AgentMode.isOn || ProcessInfo.processInfo.environment["VIDEOPROMPTER_LUMIX"] == "1")
  }

  /// A command sent just after launch waits for a plugged-in camera to finish connecting.
  func waitUntilReady(seconds: Double = 4) async {
    guard started else { return }
    let deadline = Date().addingTimeInterval(seconds)
    while !sessionOpen, Date() < deadline { try? await Task.sleep(for: .milliseconds(100)) }
  }

  func start() {
    guard !started, Self.mayBrowse else { return }
    started = true
    browser.delegate = self
    browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue: ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue)!
    browser.start()
  }

  // MARK: Commands

  func setRecording(_ on: Bool) async -> String? {
    guard sessionOpen else { return "No LUMIX camera is connected over USB." }
    isSwitching = true; defer { isSwitching = false }
    let ok = await send(LumixPTP.movieRecControl, [on ? LumixPTP.recordStart : LumixPTP.recordStop]).ok
    await refreshRecordState()
    // The camera can take a moment to switch; check again shortly so the tally never lies for long.
    try? await Task.sleep(for: .milliseconds(600))
    await refreshRecordState()
    return ok ? nil : "The camera refused to \(on ? "start" : "stop") recording. Check it is in a video mode with a card inserted."
  }

  func set(_ setting: LumixPTP.Setting, to raw: UInt32) async -> String? {
    guard sessionOpen else { return "No LUMIX camera is connected over USB." }
    let ok = await send(LumixPTP.setProperty, [setting.code], out: LumixPTP.setPayload(setting, value: raw)).ok
    await refreshSettings()
    return ok ? nil : "The camera did not accept \(setting.title) \(LumixPTP.label(setting, raw)). It may be set by the camera's mode (for example Auto)."
  }

  /// A person's value ("800", "1/50", "f/2.8", "5600K", "Auto") to the camera's raw value, from the camera's own list.
  func raw(for setting: LumixPTP.Setting, text: String) -> UInt32? {
    let wanted = text.lowercased().replacingOccurrences(of: " ", with: "")
    let options = choices[setting] ?? []
    return options.first { option in
      let label = LumixPTP.label(setting, option).lowercased()
      return label == wanted || label == "f/" + wanted || label == wanted + "k" || label == "1/" + wanted
    }
  }

  // MARK: Polling

  private func connected(_ camera: ICCameraDevice) {
    device = camera
    camera.delegate = self
    openSession()
  }

  private func openSession() {
    guard let camera = device else { return }
    let box = Box(camera)
    camera.requestOpenSession(options: [:]) { [weak self] error in
      let message = error?.localizedDescription
      Task { @MainActor in
        guard let self, self.device === box.value, !self.sessionOpen else { return }
        if let message {
          self.lastError = "Could not open the camera: \(message)"
          try? await Task.sleep(for: .seconds(2)); self.openSession(); return
        }
        self.generation += 1; self.failedPolls = 0
        self.sessionOpen = true
        self.name = box.value.name ?? "LUMIX"
        self.lastError = nil
        await self.refreshChoices()
        self.startPolling()
      }
    }
  }

  private func disconnected() {
    sessionLost()
    device = nil
  }

  /// No session, no claims: the tally and controls go away until the camera answers again.
  private func sessionLost() {
    NSLog("LUMIX session lost (generation %d)", generation)
    generation += 1
    pollTask?.cancel(); pollTask = nil
    sessionOpen = false; name = nil
    record = .standby; recordingSince = nil; values = [:]; choices = [:]; movieSecondsLeft = nil
  }

  /// The session closed under us (camera asleep, cable glitch): clear state, then try to open it again.
  private func reconnect() {
    sessionLost()
    Task { try? await Task.sleep(for: .seconds(1)); self.openSession() }
  }

  private func startPolling() {
    pollTask?.cancel()
    pollTask = Task { [weak self] in
      var tick = 0
      while !Task.isCancelled {
        guard let self else { return }
        await self.refreshRecordState()
        if self.choicesStale { self.choicesStale = false; await self.refreshChoices() }
        else if tick % 6 == 0 { await self.refreshSettings() }
        tick += 1
        try? await Task.sleep(for: .milliseconds(400))
      }
    }
  }

  func refreshRecordState() async {
    guard sessionOpen else { return }
    let session = generation
    let reply = await send(LumixPTP.pollStatus, [LumixPTP.recordingState])
    guard session == generation else { return }
    guard reply.ok, let state = LumixPTP.properties(reply.data)[LumixPTP.recordingState] else {
      // A refusal (busy while saving a take) is still an answer. About 2 s of silence means the link is gone:
      // stop trusting the last state rather than show REC that may be false.
      if !reply.answered { failedPolls += 1; if failedPolls >= 5 { reconnect() } }
      return
    }
    failedPolls = 0
    let next: RecordState = state == 1 ? .recording : state == 0 ? .standby : .busy(state)
    if next == .recording && record != .recording { recordingSince = Date() }
    if next != .recording { recordingSince = nil }
    if next != record { record = next }
  }

  private func refreshSettings() async {
    guard sessionOpen else { return }
    let session = generation
    var next = values
    for setting in LumixPTP.Setting.allCases {
      let reply = await send(LumixPTP.getProperty, [setting.group])
      if reply.ok, let value = LumixPTP.properties(reply.data)[setting.code] { next[setting] = value }
    }
    guard session == generation else { return }
    if next != values { values = next }
    let media = await send(LumixPTP.pollStatus, [LumixPTP.mediaGroup])
    if media.ok, session == generation { movieSecondsLeft = LumixPTP.properties(media.data)[LumixPTP.movieSecondsLeft] }
  }

  /// What each setting allows depends on the lens and mode, so this runs again when the camera reports a change.
  private func refreshChoices() async {
    let session = generation
    for setting in LumixPTP.Setting.allCases {
      let reply = await send(LumixPTP.listProperty, [setting.code])
      guard session == generation else { return }
      // Straight after a take the camera can answer with an empty list; keep the old one and ask again.
      if reply.ok, let list = LumixPTP.allowedValues(reply.data, valueSize: setting.valueSize), !list.values.isEmpty {
        choices[setting] = list.values; values[setting] = list.current
      } else { choicesStale = true } // the camera was busy; try again on the next poll
    }
    await refreshSettings()
  }

  /// Commands retry while the camera says it is busy (it is for a second or two after a take, while it saves the clip).
  private func send(_ code: UInt16, _ params: [UInt32], out: Data? = nil) async -> (ok: Bool, data: Data, answered: Bool) {
    // For about 4 s after a take the camera answers setting changes with Invalid Parameter (measured 22 Nov 2026), so a change waits up to 8 s.
    let attempts = code == LumixPTP.setProperty ? 32 : 12
    let session = generation
    for attempt in 0..<attempts {
      let reply = await serialized { await self.sendOnce(code, params, out: out, session: session) }
      let retry = reply.code == LumixPTP.deviceBusy || (code == LumixPTP.setProperty && reply.code == LumixPTP.invalidParameter)
      guard retry, attempt < attempts - 1 else {
        if reply.code != LumixPTP.ok { NSLog("LUMIX 0x%04x %@ -> %@", code, params.map { String(format: "0x%08x", $0) }.joined(separator: " "), reply.code.map { String(format: "0x%04x", $0) } ?? "no reply") }
        return (reply.code == LumixPTP.ok, reply.data, reply.code != nil)
      }
      try? await Task.sleep(for: .milliseconds(250))
    }
    return (false, Data(), false)
  }

  /// One transaction at a time: the poll and a person's change must never interleave on the wire.
  private var tail: Task<Void, Never>?
  private func serialized<T: Sendable>(_ work: @escaping @MainActor () async -> T) async -> T {
    let previous = tail
    let task = Task { @MainActor in _ = await previous?.value; return await work() }
    tail = Task { @MainActor in _ = await task.value }
    return await task.value
  }

  private func sendOnce(_ code: UInt16, _ params: [UInt32], out: Data?, session: Int) async -> (code: UInt16?, data: Data) {
    guard let device, sessionOpen, session == generation else { return (nil, Data()) }
    transaction &+= 1
    let command = LumixPTP.command(code, params, transaction: transaction)
    return await withCheckedContinuation { continuation in
      device.requestSendPTPCommand(command, outData: out) { data, response, error in
        continuation.resume(returning: (error == nil ? LumixPTP.responseCode(response) : nil, data))
      }
    }
  }
}

extension LumixCamera: ICDeviceBrowserDelegate {
  nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
    guard let camera = device as? ICCameraDevice, camera.usbVendorID == LumixPTP.usbVendorID else { return }
    let box = Box(camera)
    Task { @MainActor in if self.device == nil { self.connected(box.value) } }
  }
  nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
    let id = ObjectIdentifier(device)
    Task { @MainActor in if self.device.map(ObjectIdentifier.init) == id { self.disconnected() } }
  }
}

extension LumixCamera: ICCameraDeviceDelegate {
  nonisolated func didRemove(_ device: ICDevice) {
    let id = ObjectIdentifier(device)
    Task { @MainActor in if self.device.map(ObjectIdentifier.init) == id { self.disconnected() } }
  }
  nonisolated func device(_ device: ICDevice, didCloseSessionWithError error: (any Error)?) {
    let id = ObjectIdentifier(device)
    Task { @MainActor in if self.device.map(ObjectIdentifier.init) == id { self.reconnect() } }
  }
  nonisolated func device(_ device: ICDevice, didOpenSessionWithError error: (any Error)?) {}
  /// The camera announces changes itself; a record button pressed on the body shows within one poll anyway.
  nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {
    let code = LumixPTP.eventCode(eventData)
    Task { @MainActor in
      if code == LumixPTP.propertyChangedEvent { self.choicesStale = true }
      await self.refreshRecordState()
    }
  }
  nonisolated func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {}
  nonisolated func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {}
  nonisolated func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {}
  nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: (any Error)?) {}
  nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: (any Error)?) {}
  nonisolated func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
  nonisolated func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
  nonisolated func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}
  nonisolated func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {}
}

/// ImageCaptureCore objects are not Sendable; they are only used on the main actor here.
private struct Box<T>: @unchecked Sendable { let value: T; init(_ value: T) { self.value = value } }
