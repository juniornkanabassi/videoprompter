#if os(macOS)
@preconcurrency import AVFoundation
import AppKit
import Combine
import CryptoKit
import Darwin
import Network
import PrompterCore
import SwiftUI
import Synchronization
import VideoToolbox

/// Window › iPad. The camera this Mac shows goes to Video
/// Prompter on an iPad, which puts it behind the script, and the iPad's presenter can be driven
/// from here. Both share one connection, kept open while either is on. Over USB-C it travels through usbmuxd, the channel Finder and Xcode
/// use to talk to an iPad, so it needs no network and no pairing beyond "Trust This Computer".
/// An iPad that allows it is also found on the same Wi-Fi with Bonjour. USB-C wins when both are
/// there: it is faster and nothing else shares it.
///
/// The camera is the one the Second monitor window shows, from the same shared session, so a DeckLink
/// or ATEM feed is opened once. Frames are encoded to H.264 in hardware at up to 1080p.
@MainActor final class IPadCameraSender: ObservableObject, PadRelayLink {
  static let shared = IPadCameraSender()

  /// UI API mirrors PadStore: Bool mirror/flip/editing/cleanScreen/micOn, pictureMode/priority
  /// enums, source lists and selection, recordingState, micMeter.levelDB. Observe micMeter
  /// directly so level updates redraw only the meter. Use the set/select methods
  /// to send intent; iPad-owned values change when its State acknowledges them.
  var mirror: Bool { iPadState?.look?.horizontalMirror ?? false }
  var flip: Bool { iPadState?.look?.verticalMirror ?? false }
  var editing: Bool { iPadState?.editing ?? false }
  var cleanScreen: Bool { iPadState?.cleanScreen ?? false }
  var pictureMode: PadRemote.PictureMode { iPadState?.pictureMode ?? .off }
  var picturePriority: PadRemote.PicturePriority { iPadState?.picturePriority ?? .realTime720p }
  @Published private(set) var macMicOn = true
  var micOn: Bool { iPadState?.micOn ?? macMicOn }
  @Published private(set) var macStatus = PadRemote.MacStatus()
  var cameraSources: [PadRemote.Source] { macStatus.cameras ?? [] }
  var selectedCamera: String? { macStatus.selectedCamera }
  var cameraOn: Bool { isOn }
  var microphoneSources: [PadRemote.Source] {
    iPadState?.voiceSource == "iPad" ? (iPadState?.microphoneSources ?? []) : (macStatus.microphones ?? [])
  }
  var selectedMicrophone: String? {
    iPadState?.voiceSource == "iPad" ? iPadState?.selectedMicrophone : macStatus.selectedMicrophone
  }
  var recordingState: PadRemote.RecordingState { macStatus.recording ?? .unknown }
  let micMeter = RemoteMicMeter()
  let iPadMicMeter = RemoteMicMeter()
  func setVoiceSource(_ value: String) {
    if value == "iPad" { chooseMicrophone("", onIPad: true) }
    else { send(.voiceSource(value)) }
  }
  func setMirror(_ value: Bool) { send(.look(.init(horizontalMirror: value))) }
  func setFlip(_ value: Bool) { send(.look(.init(verticalMirror: value))) }
  func beginEditing() { send(.editing(true)) }
  func endEditing() { send(.editing(false)) }
  func setPictureMode(_ value: PadRemote.PictureMode) { send(.pictureMode(value)) }
  func setPicturePriority(_ value: PadRemote.PicturePriority) { send(.picturePriority(value)) }
  func setCleanScreen(_ value: Bool) { send(.cleanScreen(value)) }
  func setCameraOn(_ value: Bool) { cameraOwnedByIPad = false; isOn = value; publishMacStatus() }
  private var cameraOwnedByIPad = false
  private var receivingCameraRequest = false
  func selectCamera(_ id: String) {
    let camera = CameraModel.shared
    camera.refreshDevices()
    guard camera.devices.contains(where: { $0.uid == id }), !camera.recordingLocked else { return }
    camera.selectedUID = id
    if cameraOwnedByIPad && !isOn {
      receivingCameraRequest = true
      isOn = true
      receivingCameraRequest = false
    }
    if isOn { SharedCameraSession.shared.select(id) }
    publishMacStatus()
  }
  func selectMicrophone(_ id: String) {
    if iPadState?.voiceSource == "iPad" { send(.selectMicrophone(id)); return }
    selectMacMicrophone(id)
  }
  /// Use the same relay path as a selection made on the iPad itself.
  func chooseMicrophone(_ id: String, onIPad: Bool) {
    if onIPad {
      guard id.isEmpty || iPadState?.localMicrophones?.contains(where: { $0.id == id }) == true else { return }
      pendingMacMicrophone = false
      relay.stop()
      if iPadState?.localMicrophones == nil {
        send(.voiceSource("iPad"))
        send(.mode("Voice"))
      } else {
        send(.selectMicrophone(id, onIPad: true))
      }
    } else {
      send(.selectMicrophone(id, onIPad: false))
      send(.micOn(true))
      receive(.macMicrophone(id))
    }
  }

  func setCameraRotation(_ value: Int) {
    guard let rotation = CameraRotation(rawValue: value) else { return }
    if iPadState?.cameraUsesMac != false {
      CameraModel.shared.setRotation(rotation)
      publishMacStatus()
    }
    send(.cameraGuides(.init(rotation: value)))
  }

  func chooseCamera(_ id: String, onIPad: Bool) {
    if onIPad {
      guard iPadState?.localCameras?.contains(where: { $0.id == id }) == true else { return }
      send(.selectCamera(id, onIPad: true))
    } else {
      guard cameraSources.contains(where: { $0.id == id }) else { return }
      selectCamera(id)
      send(.selectCamera(id))
    }
  }

  private func selectMacMicrophone(_ id: String) {
    guard id.isEmpty || AudioCapture.inputDevices().contains(where: { $0.uid == id }) else { return }
    AppStore.shared.settings.audioDeviceUID = id.isEmpty ? nil : id
    if let session = relay.session {
      var settings = session.settings
      settings.audioDeviceUID = id.isEmpty ? nil : id
      session.updateSettings(settings)
      if let device = AudioCapture.resolvedInput(settings.audioDeviceUID) {
        relay.setChannel(AudioChannel.load(device.uid, defaults: AppStore.preferences()))
      }
    }
    publishMacStatus()
  }
  func setMicOn(_ value: Bool) {
    send(.micOn(value))
    if iPadState?.voiceSource != "iPad" {
      macMicOn = value
      value ? relay.resumeForMic() : relay.pauseForMic()
    }
    publishMacStatus()
  }

  private var statusTimer: AnyCancellable?
  private var statusTicks = 0
  private var lastResponse = Date()
  private var pickerMeter = false
  private var consoleMeterRequested: Bool?
  private var meterCapture: AudioCapture?
  private let setupMeter = InputMeter()
  private var macName = "Mac"
  private var microphones: [PadRemote.Source] = []
  /// Asked of AVFoundation and CoreAudio on the once-a-second tick or after a choice, never on the
  /// 15 Hz tick: each lookup lists every device, on the main thread.
  private var cameraList: (devices: [CameraDevice], sources: [PadRemote.Source]) = ([], [])
  private var chosenInput: AudioInputDevice?
  private var shownInputID: String?
  private var inputChannel = ""
  private weak var sampledMeter: InputMeter?
  private var meterSubscription: AnyCancellable?
  private var meterLinkSubscription: AnyCancellable?

  /// Observe the active microphone directly; source/status discovery stays on its slower tick.
  func sampleMicLevel(_ meter: InputMeter) {
    if sampledMeter !== meter {
      sampledMeter = meter
      meterSubscription = meter.$peakDBFS.sink { [weak self] level in
        guard let self else { return }
        micMeter.show(macMicOn ? Double(level) : -60)
      }
    }
    micMeter.show(macMicOn && meter.isFresh() ? Double(meter.peakDBFS) : -60)
  }

  private func refreshSources() {
    CameraModel.shared.refreshDevices()
    cameraList.devices = []  // formats can change with the same devices
    microphones = AudioCapture.inputDevices().map { .init(id: $0.uid, name: $0.name, connection: $0.connection, channels: $0.channels, sampleRate: $0.sampleRate) }
  }
  private func refreshInput() {
    let saved = AppStore.shared.settings.audioDeviceUID
    chosenInput = AudioCapture.resolvedInput(saved)
    let shown = relay.session?.settings.audioDeviceUID ?? saved
    shownInputID = shown == saved ? chosenInput?.uid : AudioCapture.resolvedInput(shown)?.uid
    inputChannel = AudioChannel.load(chosenInput?.uid ?? "", defaults: AppStore.preferences()).rawValue
  }
  /// A choice or the once-a-second tick reads the devices again and always sends; the 15 Hz tick
  /// (`fromTick`) reuses what was read and sends only a change.
  private func publishMacStatus(fromTick: Bool = false) {
    guard pipe != nil else { return }
    if !fromTick { refreshInput() }
    if consoleMeterRequested != controlsIPad {
      consoleMeterRequested = controlsIPad
      send(.microphoneMeter(controlsIPad))
    }
    let camera = CameraModel.shared
    let recorder = CameraRecorder.shared
    let session = AppStore.shared.session
    let activeMeter = (relay.session?.isActivelyRunning == true ? relay.meter : nil) ?? (recorder.isCapturing ? recorder.inputMeter :
      (session.isActivelyRunning && session.settings.mode == "Voice" && !session.followsRemote ? session.meter : nil))
    updateSetupMeter(needed: (iPadState?.cameraOnly == true || pickerMeter || (controlsIPad && iPadState?.voiceSource != "iPad")) && macMicOn && activeMeter == nil)
    let meter = activeMeter ?? (meterCapture != nil ? setupMeter : AppStore.shared.session.meter)
    sampleMicLevel(meter)
    if cameraList.devices != camera.devices {
      cameraList = (camera.devices, camera.devices.map { device in
        let info = AVCaptureDevice(uniqueID: device.uid).map { CameraSourceInfo(device: $0, displayName: device.name) }
        return .init(id: device.uid, name: device.name, connection: info?.connectionDescription,
          width: info?.width, height: info?.height, fps: info?.nominalFrameRate)
      })
    }
    let next = PadRemote.MacStatus(
      cameras: cameraList.sources,
      selectedCamera: camera.selectedUID, cameraOn: isOn,
      microphones: microphones,
      selectedMicrophone: shownInputID,
      micOn: macMicOn, recording: recorder.isRecording ? .recording : .standby,
      displayName: macName, connectionKind: pipe?.name, framesSkipped: encoder.framesSkipped, supportsMicSelection: true,
      microphoneChannel: inputChannel,
      cameraRotation: camera.guides.rotation.rawValue, cameraMirrored: camera.mirrored)
    let changed = next != macStatus
    if changed { macStatus = next }
    // The meter goes on its own (`micMeter` sink); unchanged sources wait for the next second.
    guard changed || !fromTick else { return }
    var update = next
    update.micLevelDB = micMeter.levelDB
    pipe?.send(.macStatus(update))
  }
  private func updateSetupMeter(needed: Bool) {
    let device = chosenInput
    if !needed || meterCapture?.selectedDevice.uid != device?.uid {
      meterCapture?.stop()
      meterCapture = nil
      setupMeter.reset()
    }
    guard needed, meterCapture == nil, !CaptureAccess.isAgentOrTest, CaptureAccess.mayUse(.audio), let device,
      let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1) else { return }
    let capture = AudioCapture(device: device, outputFormat: format,
      channel: AudioChannel.load(device.uid, defaults: AppStore.preferences()))
    let delivery = AudioMeterDelivery { [weak self] in self?.setupMeter.show(channelPeaks: $0) }
    do {
      try capture.start(onBuffer: { _, _, _, peak, _ in
        delivery.receive(peaks: [peak], callback: ProcessInfo.processInfo.systemUptime)
      }, onStop: { [weak self, weak capture] _ in
        Task { @MainActor in
          if self?.meterCapture === capture { self?.meterCapture = nil }
        }
      })
      meterCapture = capture
    } catch { setupMeter.reset() }
  }

  /// iPad Control's Channel menu: the same path the iPad's own request takes, so the relay and meter follow at once.
  func setMacMicrophoneChannel(_ channel: AudioChannel) { receive(.microphoneChannel(channel.rawValue)) }
  /// iPad Control's Microphone volume: the Mac's own setting, passed straight to a relay that is already listening.
  func setMacMicrophoneGain(_ gain: Double) {
    AppStore.shared.settings.inputGain = gain
    if let session = relay.session {
      var settings = session.settings
      settings.inputGain = AppStore.shared.settings.inputGain
      session.updateSettings(settings)
    }
  }

  private func receive(_ command: PadRemote.Command) {
    switch command {
    case .cameraGuides(let update):
      if let value = update.rotation, let rotation = CameraRotation(rawValue: value) {
        CameraModel.shared.setRotation(rotation)
        publishMacStatus()
      }
    case .selectCamera(let id, _): selectCamera(id)
    case .cameraOn(let value):
      if !value || !isOn { cameraOwnedByIPad = value }
      receivingCameraRequest = true
      isOn = value
      receivingCameraRequest = false
      publishMacStatus()
    case .macMicrophone(let id):
      guard let id else { pendingMacMicrophone = false; relay.stop(); send(.voiceSource("iPad")); return }
      guard id.isEmpty || AudioCapture.inputDevices().contains(where: { $0.uid == id }) else { return }
      // Re-sending the mic already in use (the iPad's automatic request) keeps the saved choice as it is.
      if id.isEmpty || id != AudioCapture.resolvedInput(AppStore.shared.settings.audioDeviceUID)?.uid { selectMacMicrophone(id) }
      macMicOn = true
      pendingMacMicrophone = iPadState?.presenting == nil
      // Keep the local mic until a presented script can actually start the relay.
      if !pendingMacMicrophone, !relay.isRelaying {
        relay.startFromIPad(settings: AppStore.shared.settings)
      }
      publishMacStatus()
    case .microphoneLevel(let level): iPadMicMeter.show(level)
    case .microphoneMeter(let value): pickerMeter = value; publishMacStatus()
    case .microphoneChannel(let value):
      guard let channel = AudioChannel(rawValue: value) else { return }
      channel.save(AudioCapture.resolvedInput(AppStore.shared.settings.audioDeviceUID)?.uid ?? "", defaults: AppStore.preferences())
      relay.setChannel(channel)
      meterCapture?.stop(); meterCapture = nil
      publishMacStatus()
    case .selectMicrophone(let id, _): selectMacMicrophone(id)
    case .micOn(let value):
      macMicOn = value
      value ? relay.resumeForMic() : relay.pauseForMic()
      publishMacStatus()
    default: break
    }
  }

  /// Sends the camera.
  @Published var isOn = false {
    didSet {
      if !receivingCameraRequest { cameraOwnedByIPad = false }
      if isOn != oldValue { isOn ? startCamera() : stopCamera() }
    }
  }
  /// Keeps the link open for the iPad window and the CLI, camera or not.
  @Published var controlsIPad = false {
    didSet {
      guard controlsIPad != oldValue else { return }
      // Closing the iPad window ends the relay even if the camera keeps the link open.
      if !controlsIPad { pendingMacMicrophone = false; relay.stop() }
      publishMacStatus()
      updateLink()
    }
  }
  /// What the iPad's presenter shows, while an iPad that reports it is connected.
  @Published private(set) var iPadState: PadRemote.State? {
    didSet {
      if iPadState == nil { pendingMacMicrophone = false }
      relay.iPadStateChanged(iPadState)
      if pendingMacMicrophone, iPadState?.presenting != nil {
        pendingMacMicrophone = false
        relay.startFromIPad(settings: AppStore.shared.settings)
      }
      if oldValue?.picturePriority != iPadState?.picturePriority, isOn, let pipe { attachCamera(pipe) }
    }
  }
  /// The Mac's microphone driving the iPad's reading, fed by every state the iPad sends.
  lazy var relay = PadVoiceRelay(link: self)
  private var pendingMacMicrophone = false
  private var relayActive = false
  /// What the menu shows under the toggles.
  @Published private(set) var status = "Off"
  /// Off by default: Wi-Fi requires the key shown on the iPad; USB-C uses the trusted cable.
  @Published var usesWiFi: Bool {
    didSet {
      defaults.set(usesWiFi, forKey: "sendCameraOverWiFi")
      if linkOn { usesWiFi ? startBrowsing() : stopBrowsing() }
    }
  }
  struct WiFiDevice: Identifiable, Equatable {
    let id: String
    let name: String
  }
  @Published private(set) var wifiDevices: [WiFiDevice] = []
  var pairingDevices: [WiFiDevice] {
    let names = defaults.dictionary(forKey: "pairedIPadNames") as? [String: String] ?? [:]
    let saved = codes.keys.filter { UUID(uuidString: $0) != nil }.map { WiFiDevice(id: $0, name: names[$0] ?? "iPad") }
    return Dictionary((wifiDevices + saved).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      .values.sorted { $0.id < $1.id }
  }
  func displayName(for device: WiFiDevice) -> String {
    pairingDevices.filter { $0.name == device.name }.count > 1
      ? "\(device.name) \(device.id.prefix(4))" : device.name
  }
  @Published var selectedWiFiID: String? {
    didSet {
      guard selectedWiFiID != oldValue else { return }
      defaults.set(selectedWiFiID, forKey: "selectedWiFiIPad")
      generation += 1
      oldIPad = false
      waitsAfterGoodbye = false
      if let old = pipe, old.name == "Wi-Fi" {
        old.send(CameraLink.Message.goodbye.encoded())
        old.close()
        lost(old)
      }
      updatePairingTarget()
      connectIfNeeded()
    }
  }
  private var unpairedDeviceID: String?
  @Published private(set) var unpairedDeviceName: String?
  @Published private(set) var pairingFailure: String?

  @Published private(set) var pairingOffer: PairingOffer?
  @Published private(set) var pairingRequestName: String?
  @Published private(set) var pairingRequestCode: String?
  private var pairingListener: NWListener?
  private var pairingConnections: [NWConnection] = []
  private var confirmedPairingConnection: NWConnection?
  private var pairingRedemption = PairingRedemption()
  private var requestConnection: NWConnection?
  private var pairingMacID: UUID {
    if let value = defaults.string(forKey: "pairingMacID"), let id = UUID(uuidString: value) { return id }
    let id = UUID(); defaults.set(id.uuidString, forKey: "pairingMacID"); return id
  }

  func refreshPairingOffer() {
    pairingListener?.cancel()
    let offer = PairingOffer(macID: pairingMacID, name: Host.current().localizedName ?? "Mac", service: pairingMacID.uuidString)
    pairingOffer = offer
    guard (!CaptureAccess.isAgentOrTest || ProcessInfo.processInfo.environment["VP_IPAD_E2E"] == "1"),
      let listener = try? NWListener(using: CameraLinkSecurity.parameters(code: offer.secret)) else { return }
    listener.service = .init(name: offer.service, type: PairingExchange.macService)
    listener.newConnectionHandler = { [weak self] connection in
      Task { @MainActor in
        guard let self, self.pairingConnections.count < 2 else { connection.cancel(); return }
        self.pairingConnections.append(connection)
        connection.start(queue: .main); PairingExchange.expire(connection)
        defer { connection.cancel(); self.pairingConnections.removeAll { $0 === connection } }
        var validExchange = false
        do {
          let request = try JSONDecoder().decode(PairingExchange.Request.self, from: await PairingExchange.receive(on: connection))
          guard let received = request.offer, request.publicKeyCommitment.count == 32,
            UUID(uuidString: request.id) != nil, !request.name.isEmpty, request.name.count <= 128, let current = self.pairingOffer,
            received == current else { throw PairingOffer.Failure.foreign }
          let key = Curve25519.KeyAgreement.PrivateKey()
          try await PairingExchange.send(key.publicKey.rawRepresentation, on: connection)
          let publicKey = try await PairingExchange.receive(on: connection)
          guard PairingExchange.commitment(publicKey) == request.publicKeyCommitment else { throw PairingOffer.Failure.foreign }
          let shared = try PairingExchange.key(key, peer: publicKey, salt: current.secret)
          let installed = try PairingExchange.open(await PairingExchange.receive(on: connection), key: shared)
          guard installed.id == request.id, installed.code == "installed" else { throw PairingOffer.Failure.foreign }
          // A newer scan replaces one still waiting; its own numbers must still be matched.
          self.requestConnection?.cancel()
          self.requestConnection = connection
          self.pairingRequestName = request.name
          self.pairingRequestCode = PairingExchange.confirmationCode(shared)
          defer { if self.requestConnection === connection { self.cancelPairingRequest() } }
          try await self.waitForPairingConfirmation(on: connection)
          validExchange = true
          try self.pairingRedemption.redeem(received, expected: current)
          self.acceptedPairing(id: request.id, code: PairingExchange.credential(shared))
          try await PairingExchange.send(PairingExchange.seal(.init(id: offer.macID.uuidString, name: offer.name, code: "accepted"), key: shared), on: connection)
          self.linkPaired(request.id)
          self.refreshPairingOffer()
        } catch {
          if validExchange { self.pairingFailure = "That code has expired or could not be verified. Choose New code and scan again." }
        }
      }
    }
    listener.start(queue: .main)
    pairingListener = listener
  }

  func stopPairingOffer() {
    pairingListener?.cancel(); pairingListener = nil; pairingOffer = nil
    pairingConnections.forEach { $0.cancel() }; pairingConnections.removeAll()
    cancelPairingRequest()
  }

  func cancelPairingRequest() {
    confirmedPairingConnection = nil
    requestConnection?.cancel(); requestConnection = nil; pairingRequestName = nil; pairingRequestCode = nil
  }

  func confirmPairingRequest() {
    guard pairingRequestCode != nil else { return }
    confirmedPairingConnection = requestConnection
  }

  private func waitForPairingConfirmation(on connection: NWConnection) async throws {
    let deadline = Date().addingTimeInterval(55)
    while confirmedPairingConnection !== connection {
      guard requestConnection === connection, Date() < deadline else { throw PairingOffer.Failure.expired }
      try await Task.sleep(for: .milliseconds(100))
    }
  }

  func requestPairing(_ device: WiFiDevice) {
    cancelPairingRequest()
    // A selected USB connection must also yield to an explicit Wi-Fi device choice.
    disconnect()
    selectedWiFiID = device.id
    wifiPicked = true
    usesWiFi = true
    controlsIPad = true
    if pairingCode(id: device.id, name: device.name) != nil { return }
    let endpoint = NWEndpoint.service(name: device.id, type: PairingExchange.padService, domain: "local.", interface: nil)
    let connection = PairingExchange.connect(endpoint)
    requestConnection = connection; pairingRequestName = device.name; pairingFailure = nil
    Task {
      defer { if requestConnection === connection { cancelPairingRequest() } }
      do {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let request = PairingExchange.Request(id: pairingMacID.uuidString, name: Host.current().localizedName ?? "Mac", publicKeyCommitment: PairingExchange.commitment(key.publicKey.rawRepresentation))
        try await PairingExchange.send(JSONEncoder().encode(request), on: connection)
        let commitment = try await PairingExchange.receive(on: connection)
        guard commitment.count == 32 else { throw PairingOffer.Failure.foreign }
        try await PairingExchange.send(key.publicKey.rawRepresentation, on: connection)
        let publicKey = try await PairingExchange.receive(on: connection)
        guard PairingExchange.commitment(publicKey) == commitment, requestConnection === connection else { throw PairingOffer.Failure.foreign }
        let shared = try PairingExchange.key(key, peer: publicKey)
        pairingRequestCode = PairingExchange.confirmationCode(shared)
        let data = try await PairingExchange.receive(on: connection)
        guard requestConnection === connection else { return }
        let reply = try PairingExchange.open(data, key: shared)
        guard reply.id == device.id, reply.code.hasPrefix("QR:") else { throw PairingOffer.Failure.foreign }
        try await waitForPairingConfirmation(on: connection)
        acceptedPairing(id: device.id, code: reply.code)
        linkPaired(device.id)
      } catch { if requestConnection === connection { pairingFailure = "Could not connect. Check the iPad and try again, or type its key." } }
    }
  }

  func disconnect() {
    automaticallyLinks = false
    controlsIPad = false
    isOn = false
    linkOn = false
    stopLink()
  }

  func pair(key: String) {
    guard let code = CameraLinkSecurity.normalised(key) else {
      pairingFailure = "Enter the full pairing key shown on the iPad."
      return
    }
    // The key replaces any stale one for the iPad being paired, or the one already chosen.
    guard let id = unpairedDeviceID ?? selectedWiFiID ?? (wifiDevices.count == 1 ? wifiDevices[0].id : nil) else {
      pairingFailure = wifiDevices.isEmpty
        ? "No iPad found on this network yet. Open Video Prompter on the iPad, then try again."
        : "Choose the iPad under Nearby iPads first, then type its key."
      return
    }
    acceptedPairing(id: id, code: code)
    linkPaired(id)
  }

  /// After any pairing: forget the old failure, switch the link on (even after Disconnect) and try at once.
  private func linkPaired(_ id: String) {
    pairingFailure = nil
    usesWiFi = true
    selectedWiFiID = id
    controlsIPad = true
    retry?.cancel()
    retryDelay = 2
    connectIfNeeded()
  }

  /// The pairing code for each iPad the user has paired over Wi-Fi, by its install ID (legacy peers use their Bonjour name).
  private var refusedLegacyIDs: Set<String> = [] {
    didSet { defaults.set(Array(refusedLegacyIDs), forKey: "forgottenWiFiIPads") }
  }
  private var codes: [String: String] {
    didSet {
      // Kept in memory even if saving fails, so this session still connects.
      if !credentialStore.save(codes, key: "sendCameraPairingCodes") {
        pairingFailure = "Connected keys could not be saved on this Mac, so you may need to pair again after restarting it."
      }
    }
  }
  private let defaults: UserDefaults
  private let credentialStore: PairingKeyStore

  init(defaults: UserDefaults = .standard, credentialStore: PairingKeyStore? = nil) {
    self.defaults = defaults
    usesWiFi = defaults.bool(forKey: "sendCameraOverWiFi")
    let store = credentialStore ?? (CaptureAccess.isAgentOrTest ? .ephemeral() : PairingKeyStore(service: "VideoPrompter.camera-pairing"))
    self.credentialStore = store
    codes = store.load([String: String].self, key: "sendCameraPairingCodes", defaults: defaults) ?? [:]
    selectedWiFiID = defaults.string(forKey: "selectedWiFiIPad")
    refusedLegacyIDs = Set(defaults.stringArray(forKey: "forgottenWiFiIPads") ?? [])
    meterLinkSubscription = micMeter.$levelDB.dropFirst()
      .sink { [weak self] level in
        self?.pipe?.send(.macStatus(.init(micLevelDB: level)))
      }
  }

  private let output = AVCaptureVideoDataOutput()
  private let encoder = LinkEncoder()
  private var mux: USBMuxListener?
  private var browser: NWBrowser?
  private var wifiTargets: [NWEndpoint] = []
  private var usbDevices: [Int] = []
  /// Set when Wi-Fi was chosen by hand in this session; until the cable is plugged in again, Wi-Fi is tried first.
  private var wifiPicked = false
  /// The open connection; settable so tests can stand one in.
  var pipe: LinkPipe?
  private var connecting = false
  /// Bumped by every start and stop, so a connection begun under one run never attaches to the
  /// next or survives the switch being turned off.
  private var generation = 0
  private var retry: Task<Void, Never>?
  private var retryDelay = 2.0
  private var linkOn = false
  private var automaticallyLinks = false
  /// The iPad said goodbye (its Disconnect, or another Mac took it over) while this Mac only linked
  /// automatically: wait for a choice here or a cable instead of taking it back every few seconds.
  private(set) var waitsAfterGoodbye = false
  private var linksOnlyAutomatically: Bool { !isOn && !controlsIPad && calls == 0 }

  /// Discovery is independent of camera capture and the Remote window.
  func startDiscovering() {
    guard !CaptureAccess.isAgentOrTest else { return }
    automaticallyLinks = true
    updateLink()
  }
  /// CLI and MCP calls under way, each keeping the link open while it runs.
  private var calls = 0
  /// An iPad from before version 2 answered without its state: it cannot be controlled, and a
  /// link without a picture would leave it on a black Mac camera, so none is kept open.
  private var oldIPad = false

  /// Drives the iPad's presenter. Nothing happens unless an iPad is connected.
  func send(_ command: PadRemote.Command) {
    pipe?.send(command)
  }

  /// Keeps the link open for `body`, as the window does while it is open.
  func whileLinked<T>(_ body: () async -> T) async -> T {
    calls += 1
    updateLink()
    defer {
      calls -= 1
      updateLink()
    }
    return await body()
  }

  /// While the voice relay runs, only a little video may queue, so its word messages are never far behind.
  func setRelayActive(_ active: Bool) {
    relayActive = active
    pipe?.videoLimit.store(active ? 256_000 : 3_000_000, ordering: .relaxed)
  }

  /// The iPad answered but is too old to be controlled.
  var iPadIsOld: Bool { oldIPad }

  /// Tests turn this off so that switching the remote on never looks for an iPad.
  var searchesForIPad = true

  private func updateLink() {
    let resumed = waitsAfterGoodbye && !linksOnlyAutomatically
    if resumed { waitsAfterGoodbye = false }
    let wanted = searchesForIPad && (automaticallyLinks || isOn || controlsIPad || calls > 0)
    guard wanted != linkOn else { if resumed { connectIfNeeded() }; return }
    linkOn = wanted
    wanted ? startLink() : stopLink()
  }

  /// Tests exercise the session with generated frames, never capture hardware.
  var capturesCamera = true
  private var cameraRetained = false

  private func startCamera() {
    if !capturesCamera {
      if let pipe { attachCamera(pipe) }
      updateLink()
      return
    }
    oldIPad = false
    // First use: an input made before the grant stays black, so ask first and attach once allowed,
    // if the camera is still wanted then. Agent and test runs are never asked and stay not determined.
    if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
      updateLink()
      Task { [weak self] in
        _ = await CaptureAccess.request(.video)
        guard let self, self.isOn, !self.cameraRetained,
          AVCaptureDevice.authorizationStatus(for: .video) != .notDetermined else { return }
        self.startCamera()
      }
      return
    }
    let camera = CameraModel.shared
    camera.refresh()
    camera.start()
    guard let uid = camera.selectedUID else {
      status = "Choose a camera in the Second monitor window first"
      isOn = false
      return
    }
    let shared = SharedCameraSession.shared
    shared.select(uid)
    shared.retain()
    cameraRetained = true
    let output = self.output
    output.alwaysDiscardsLateVideoFrames = true
    output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
    output.setSampleBufferDelegate(encoder, queue: encoder.captureQueue)
    shared.reconfigure { session in
      session.beginConfiguration()
      if !session.outputs.contains(output), session.canAddOutput(output) { session.addOutput(output) }
      CameraRotation.keepSensorOrientation(output.connection(with: .video))
      session.commitConfiguration()
    }
    if let pipe { attachCamera(pipe) }
    updateLink()
    // The link may already be up but idle, after an older iPad was let go.
    connectIfNeeded()
  }

  private func stopCamera() {
    if let pipe {
      if iPadState != nil {
        // Still connected for the remote: the iPad goes back to its own camera once the last
        // frame in flight has gone.
        encoder.finish(pipe)
      } else {
        encoder.attach(nil)
        pipe.send(CameraLink.Message.goodbye.encoded())
        pipe.close()
      }
    } else {
      encoder.attach(nil)
    }
    guard cameraRetained else { updateLink(); return }
    cameraRetained = false
    let output = self.output
    let shared = SharedCameraSession.shared
    shared.reconfigure { session in
      session.beginConfiguration()
      session.removeOutput(output)
      session.commitConfiguration()
    }
    shared.release()
    if let pipe { status = Self.connected(over: pipe.name, sending: false) }
    updateLink()
  }

  private func startLink() {
    generation += 1
    oldIPad = false
    status = "Looking for an iPad…"
    let mux = USBMuxListener { [weak self] devices in
      Task { @MainActor in self?.usbChanged(devices) }
    }
    mux.start()
    self.mux = mux
    if usesWiFi { startBrowsing() }
  }

  private func startBrowsing() {
    guard browser == nil else { return }
    let browser = NWBrowser(for: .bonjour(type: CameraLink.bonjourType, domain: nil), using: .tcp)
    browser.stateUpdateHandler = { [weak self, weak browser] state in
      guard case .failed = state else { return }
      Task { @MainActor in
        guard let self, self.browser === browser else { return }
        self.browser?.cancel()
        self.browser = nil
        try? await Task.sleep(for: .seconds(2))
        if self.linkOn && self.usesWiFi { self.startBrowsing() }
      }
    }
    browser.browseResultsChangedHandler = { [weak self] results, _ in
      let endpoints = results.map(\.endpoint)
      Task { @MainActor in self?.wifiChanged(endpoints) }
    }
    browser.start(queue: .main)
    self.browser = browser
  }

  private func stopBrowsing() {
    browser?.cancel()
    browser = nil
    wifiTargets = []
    wifiDevices = []
    unpairedDeviceID = nil
    unpairedDeviceName = nil
    pairingFailure = nil
    if pipe?.name == "Wi-Fi" { pipe?.close() }
  }

  private func stopLink() {
    generation += 1
    retry?.cancel()
    mux?.stop()
    mux = nil
    stopBrowsing()
    usbDevices = []
    pipe?.send(CameraLink.Message.goodbye.encoded())
    pipe?.close()
    pipe = nil
    if cameraOwnedByIPad { cameraOwnedByIPad = false; isOn = false }
    meterCapture?.stop()
    meterCapture = nil
    statusTimer = nil
    meterSubscription = nil
    sampledMeter = nil
    micMeter.show(-60)
    macMicOn = true
    macStatus = PadRemote.MacStatus()
    pickerMeter = false
    iPadState = nil
    status = "Off"
  }

  private func usbChanged(_ devices: [Int]) {
    // A plugged or swapped iPad may be an updated one.
    if devices != usbDevices { oldIPad = false; if !devices.isEmpty { wifiPicked = false; waitsAfterGoodbye = false } }
    usbDevices = devices
    if !wifiPicked, !devices.isEmpty, let old = pipe, old.name == "Wi-Fi" { old.close(); lost(old) }
    connectIfNeeded()
  }

  /// Only paired iPads are sent to. A new one is paired once, with the code its Settings show.
  func wifiChanged(_ endpoints: [NWEndpoint]) {
    wifiTargets = endpoints
    let discovered = endpoints.compactMap(Self.serviceName).map {
      let peer = PadIdentity.peer(serviceName: $0)
      return WiFiDevice(id: peer.id, name: peer.name)
    }
    wifiDevices = Dictionary(discovered.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      .values.sorted { $0.id < $1.id }
    var names = defaults.dictionary(forKey: "pairedIPadNames") as? [String: String] ?? [:]
    for device in wifiDevices { names[device.id] = device.name }
    defaults.set(names, forKey: "pairedIPadNames")
    updatePairingTarget()
    connectIfNeeded()
  }

  private func updatePairingTarget() {
    let device = wifiDevices.first {
      (selectedWiFiID == nil || $0.id == selectedWiFiID) && codes[$0.id] == nil
    }
    unpairedDeviceID = device?.id
    unpairedDeviceName = device?.name
  }

  func pairingCode(id: String, name: String) -> String? {
    codes[id] ?? (refusedLegacyIDs.contains(id) ? nil : (codes[name] ?? (id != name ? codes["iPad"] : nil)))
  }

  func acceptedPairing(id: String, code: String) {
    refusedLegacyIDs.remove(id)
    codes[id] = code
  }

  func forgetIPad(id: String) {
    codes[id] = nil
    refusedLegacyIDs.insert(id)
    if selectedWiFiID == id { disconnect(); selectedWiFiID = nil }
    updatePairingTarget()
  }

  func refusedPairing(id: String, name: String) {
    // An unauthenticated peer cannot revoke a stored credential.
    unpairedDeviceID = id
    unpairedDeviceName = name
    pairingFailure = "Pairing failed. Check the key on the iPad and try again."
  }

  private static func serviceName(_ endpoint: NWEndpoint) -> String? {
    if case .service(let name, _, _, _) = endpoint { return name }
    return nil
  }

  /// Tries each USB-C device, then each iPad on Wi-Fi, until one answers. An iPhone, or an iPad
  /// without Video Prompter open, refuses the port and the next is tried.
  private func connectIfNeeded() {
    guard linkOn, pipe == nil, !connecting, isOn || !oldIPad, !(waitsAfterGoodbye && linksOnlyAutomatically) else { return }
    connecting = true
    let usb = usbDevices
    let wifiFirst = wifiPicked
    let wifi = wifiTargets
    let run = generation
    Task {
      var opened: LinkPipe?
      // The cable needs no key, so it always works; it comes second only after a hand-picked Wi-Fi iPad.
      func openUSB() async -> LinkPipe? {
        for device in usb {
          if let socket = await USBMux.connect(device: device, port: CameraLink.usbPort) { return SocketPipe(socket: socket, name: "USB-C") }
        }
        return nil
      }
      if !wifiFirst { opened = await openUSB() }
      if opened == nil {
        for endpoint in wifi {
          guard let serviceName = Self.serviceName(endpoint) else { continue }
          let peer = PadIdentity.peer(serviceName: serviceName)
          guard selectedWiFiID == nil || selectedWiFiID == peer.id else { continue }
          // A legacy key is only migrated after this specific device proves it owns that key.
          guard let code = pairingCode(id: peer.id, name: peer.name) else { continue }
          let result = await NetworkPipe.open(endpoint, code: code)
          guard run == generation, usesWiFi else {
            if case .opened(let stale) = result { stale.close() }
            break
          }
          switch result {
          case .opened(let pipe):
            acceptedPairing(id: peer.id, code: code)
            opened = pipe
          case .refused:
            // The iPad has a different code now: pair again next time it is seen.
            refusedPairing(id: peer.id, name: peer.name)
          case .unreachable:
            break
          }
          if opened != nil { break }
        }
      }
      if opened == nil, wifiFirst { opened = await openUSB() }
      connecting = false
      // Turned off, restarted, or Wi-Fi switched off while this was connecting: drop it.
      guard linkOn, run == generation, opened?.name != "Wi-Fi" || usesWiFi else {
        opened?.close()
        if linkOn { connectIfNeeded() }
        return
      }
      guard let opened else {
        status = usb.isEmpty && wifi.isEmpty
          ? "Looking for an iPad…"
          : "Open Video Prompter on the iPad"
        // A device is there but the app was not listening yet: try again shortly.
        if !usb.isEmpty || !wifi.isEmpty { scheduleRetry() }
        return
      }
      use(opened)
    }
  }

  func use(_ pipe: LinkPipe) {
    retryDelay = 2
    self.pipe = pipe
    unpairedDeviceName = nil
    pairingFailure = nil
    macName = Host.current().localizedName ?? "Mac"
    refreshSources()
    statusTicks = 0
    lastResponse = Date()
    macStatus = PadRemote.MacStatus()
    pickerMeter = false
    consoleMeterRequested = nil
    statusTimer = Timer.publish(every: 1.0 / 15, on: .main, in: .common).autoconnect()
      .sink { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          if self.iPadState?.linkHeartbeat == true && Date().timeIntervalSince(self.lastResponse) > 8 {
            self.pipe?.close()
            if let pipe = self.pipe { self.lost(pipe) }
            return
          }
          self.statusTicks += 1
          if self.statusTicks % 15 == 0 { self.refreshSources() }
          self.publishMacStatus(fromTick: self.statusTicks % 15 != 0)
        }
      }
    if relayActive { pipe.videoLimit.store(256_000, ordering: .relaxed) }
    status = Self.connected(over: pipe.name, sending: isOn)
    pipe.onClose = { [weak self, weak pipe] in
      Task { @MainActor in if let pipe { self?.lost(pipe) } }
    }
    // The script text last received on this connection.
    let lastText = Mutex<String?>(nil)
    pipe.onMessage = { [weak self, weak pipe] message in
      if case .goodbye = message {
        Task { @MainActor in
          guard let self, let pipe, self.pipe === pipe else { return }
          if self.linksOnlyAutomatically { self.waitsAfterGoodbye = true }
          pipe.close()
          self.lost(pipe)
        }
        return
      }
      if case .command(let command) = message {
        Task { @MainActor in
          if let self, let pipe, self.pipe === pipe { self.lastResponse = Date(); self.receive(command) }
        }
        return
      }
      guard case .state(var state) = message else { return }
      lastText.withLock { state.restoreText(&$0) }
      // Whatever the iPad says, the window's slider and the CLI get sane numbers.
      state.words = min(max(state.words, 0), 10_000_000)
      state.word = min(max(state.word, 0), state.words)
      Task { @MainActor in if let self, let pipe, self.pipe === pipe { self.lastResponse = Date(); self.iPadState = state; self.iPadMicMeter.show(state.micLevelDB ?? -60) } }
    }
    pipe.startReading()
    pipe.send(CameraLink.Message.hello(name: macName, version: CameraLink.protocolVersion).encoded())
    if isOn { attachCamera(pipe) }
    publishMacStatus()
    // A current iPad answers the hello at once.
    Task { [weak self, weak pipe] in
      try? await Task.sleep(for: .seconds(3))
      guard let self, let pipe, self.pipe === pipe, iPadState == nil, !isOn else { return }
      oldIPad = true
      pipe.send(CameraLink.Message.goodbye.encoded())
      pipe.close()
      // A sleeping or still-launching iPad is silent too, so ask again later rather than giving up for good.
      let run = generation
      try? await Task.sleep(for: .seconds(10))
      guard run == generation, oldIPad, self.pipe == nil else { return }
      oldIPad = false
      connectIfNeeded()
    }
  }

  private func attachCamera(_ pipe: LinkPipe) {
    let priority = iPadState?.picturePriority ?? .realTime720p
    encoder.attach(pipe, bitRate: priority.bitRate(overUSB: pipe.name == "USB-C"), longSide: priority.longSide)
    status = Self.connected(over: pipe.name, sending: true)
  }

  private static func connected(over transport: String, sending: Bool) -> String {
    sending ? "Sending to iPad over \(transport)" : "Connected to iPad over \(transport)"
  }

  /// How the iPad is connected, while it is.
  var transport: String? { pipe?.name }

  private func lost(_ old: LinkPipe) {
    guard pipe === old else { return }
    encoder.attach(nil)
    pipe = nil
    if cameraOwnedByIPad { cameraOwnedByIPad = false; isOn = false }
    meterCapture?.stop()
    meterCapture = nil
    statusTimer = nil
    meterSubscription = nil
    sampledMeter = nil
    micMeter.show(-60)
    macMicOn = true
    macStatus = PadRemote.MacStatus()
    pickerMeter = false
    iPadState = nil
    guard linkOn else { return }
    if oldIPad, !isOn {
      status = "Update Video Prompter on the iPad, then open the iPad window again"
      return
    }
    status = "Looking for an iPad…"
    scheduleRetry()
  }

  private func scheduleRetry() {
    retry?.cancel()
    let delay = retryDelay
    retryDelay = min(30, retryDelay * 2)
    retry = Task { [weak self] in
      try? await Task.sleep(for: .seconds(delay))
      guard !Task.isCancelled else { return }
      self?.connectIfNeeded()
    }
  }
}

/// Window › iPad, with what the link is doing underneath.
struct IPadCameraCommands: Commands {
  @ObservedObject var sender: IPadCameraSender
  @Environment(\.openWindow) private var openWindow
  var body: some Commands {
    CommandGroup(after: .windowList) {
      Button("iPad Control…") { openWindow(id: "ipad-remote") }
        .keyboardShortcut("i", modifiers: [.option, .command])
        .help("Choose the script on the iPad and control its reading")
    }
  }
}

// MARK: - Encoding

/// Camera frames in, H.264 messages out. Works on its own queues; `@unchecked Sendable` because
/// the session's state belongs to `captureQueue`, and what VideoToolbox's callback thread shares
/// sits behind a mutex.
final class LinkEncoder: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
  let captureQueue = DispatchQueue(label: "VideoPrompter.ipadlink.capture", qos: .userInteractive)
  private struct Target {
    var pipe: LinkPipe?
    var bitRate = 10_000_000
    var longSide = 1920
    var generation = 0
  }
  private let target = Mutex(Target())
  private var session: VTCompressionSession?
  private var sessionSize: CMVideoDimensions?
  private var sessionGeneration = -1
  /// The parameter sets last sent, so they go again only when they change.
  private let lastSets = Mutex<[Data]>([])
  private var forceKeyFrame = false
  private let skipped = Atomic<Int>(0)
  var framesSkipped: Int { skipped.load(ordering: .relaxed) }
  /// Frames inside the encoder, not yet queued on the pipe. Counted with the pipe's waiting frames
  /// when deciding to admit a frame, so two frames cannot both pass while a write is stalled.
  private let encoding = Mutex(0)

  func attach(_ pipe: LinkPipe?, bitRate: Int = 10_000_000, longSide: Int = 1920) {
    skipped.store(0, ordering: .relaxed)
    target.withLock {
      $0.pipe = pipe
      $0.bitRate = bitRate
      $0.longSide = longSide
      $0.generation += 1
    }
  }

  func captureOutput(
    _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
  ) {
    let (pipe, bitRate, longSide, generation) = target.withLock { ($0.pipe, $0.bitRate, $0.longSide, $0.generation) }
    guard let pipe, let image = sampleBuffer.imageBuffer else {
      if session != nil { tearDown() }
      return
    }
    // The cable or Wi-Fi is behind: skip this frame rather than queue it, and start the next
    // one clean so the iPad never shows a smeared picture. One frame may wait behind the one being
    // written, counting the one still being encoded; a second would only be older by the time it
    // went. Dropped before encoding, so no encoded reference frame is ever lost.
    if pipe.pendingBytes > pipe.videoLimit.load(ordering: .relaxed) || !admit(pipe) {
      skipped.add(1, ordering: .relaxed)
      forceKeyFrame = true
      return
    }
    let size = CMVideoDimensions(width: Int32(CVPixelBufferGetWidth(image)), height: Int32(CVPixelBufferGetHeight(image)))
    if session == nil || generation != sessionGeneration || sessionSize.map({ $0.width != size.width || $0.height != size.height }) == true {
      tearDown()
      makeSession(size: size, bitRate: bitRate, longSide: longSide)
      sessionGeneration = generation
    }
    guard let session else { skipped.add(1, ordering: .relaxed); release(); return }
    let options: CFDictionary? = forceKeyFrame ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
    forceKeyFrame = false
    let status = VTCompressionSessionEncodeFrame(
      session, imageBuffer: image, presentationTimeStamp: sampleBuffer.presentationTimeStamp,
      duration: .invalid, frameProperties: options, infoFlagsOut: nil
    ) { [weak self] status, _, encoded in
      guard let self else { return }
      // Released after it is queued, so the frame is always counted in one place or the other.
      defer { self.release() }
      guard status == noErr, let encoded else { self.skipped.add(1, ordering: .relaxed); return }
      self.send(encoded, to: pipe)
    }
    // The handler never runs for a frame VideoToolbox refused.
    if status != noErr { skipped.add(1, ordering: .relaxed); release() }
  }

  /// Reserves the encoder slot unless a frame is already encoding or waiting to be written.
  private func admit(_ pipe: LinkPipe) -> Bool {
    encoding.withLock { count in
      guard count + pipe.videoFramesWaiting == 0 else { return false }
      count += 1
      return true
    }
  }

  private func release() { encoding.withLock { $0 -= 1 } }

  /// Frames reserved in the encoder, for tests.
  var framesEncoding: Int { encoding.withLock { $0 } }

  /// Returns once every frame given so far has come out of the encoder and onto the pipe.
  func drain() {
    captureQueue.sync { if let session { VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid) } }
  }

  /// The output picture: the camera's own shape, no larger than `longSide` on its long side.
  static func encodedSize(_ size: CMVideoDimensions, longSide: Int = 1920) -> CMVideoDimensions {
    let long = max(size.width, size.height)
    guard Int(long) > longSide else { return size }
    let scale = Double(longSide) / Double(long)
    // H.264 wants even sizes.
    func even(_ value: Int32) -> Int32 { Int32((Double(value) * scale / 2).rounded()) * 2 }
    return CMVideoDimensions(width: even(size.width), height: even(size.height))
  }

  private func makeSession(size: CMVideoDimensions, bitRate: Int, longSide: Int) {
    let out = Self.encodedSize(size, longSide: longSide)
    var made: VTCompressionSession?
    let spec = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
    guard
      VTCompressionSessionCreate(
        allocator: nil, width: out.width, height: out.height, codecType: kCMVideoCodecType_H264,
        encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil,
        outputCallback: nil, refcon: nil, compressionSessionOut: &made) == noErr,
      let made
    else { return }
    let properties: [CFString: Any] = [
      kVTCompressionPropertyKey_RealTime: true,
      kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
      kVTCompressionPropertyKey_AllowFrameReordering: false,
      kVTCompressionPropertyKey_AverageBitRate: bitRate,
      // A key frame every half second, so a frame the link lost anyway recovers quickly; a frame
      // dropped here asks for one at once. The low-latency encoder honours the frame count, not the duration.
      kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 0.5,
      kVTCompressionPropertyKey_MaxKeyFrameInterval: 15,
      kVTCompressionPropertyKey_ExpectedFrameRate: 30,
    ]
    for (key, value) in properties { VTSessionSetProperty(made, key: key, value: value as CFTypeRef) }
    VTCompressionSessionPrepareToEncodeFrames(made)
    session = made
    sessionSize = size
    lastSets.withLock { $0 = [] }
  }

  /// Stops sending to `pipe`, and once the frames in flight have gone, tells the iPad the
  /// picture has ended. On the capture queue, after any frame being encoded.
  func finish(_ pipe: LinkPipe) {
    attach(nil)
    captureQueue.async { [self] in
      tearDown()
      pipe.send(CameraLink.Message.format(width: 0, height: 0, parameterSets: []).encoded())
    }
  }

  private func tearDown() {
    if let session {
      // Delivers every frame still in the encoder first, so none follows the end of the picture.
      VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
      VTCompressionSessionInvalidate(session)
    }
    session = nil
    sessionSize = nil
  }

  /// Called by VideoToolbox on its own thread, in order.
  private func send(_ sample: CMSampleBuffer, to pipe: LinkPipe) {
    guard let format = sample.formatDescription, let data = try? sample.dataBuffer?.dataBytes() else { return }
    let attachments = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]])?.first
    let keyFrame = !(attachments?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
    if keyFrame {
      let sets = Self.parameterSets(format)
      let changed = lastSets.withLock { last in
        defer { last = sets }
        return last != sets
      }
      if changed {
        let size = CMVideoFormatDescriptionGetDimensions(format)
        pipe.send(CameraLink.Message.format(width: Int(size.width), height: Int(size.height), parameterSets: sets).encoded())
      }
    }
    let micros = UInt64(max(0, sample.presentationTimeStamp.seconds * 1_000_000))
    pipe.send(CameraLink.Message.frame(time: micros, keyFrame: keyFrame, data: data).encoded())
  }

  private static func parameterSets(_ format: CMFormatDescription) -> [Data] {
    var count = 0
    CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
      format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
      parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
    return (0..<count).compactMap { index in
      var pointer: UnsafePointer<UInt8>?
      var size = 0
      guard
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
          format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
          parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
        let pointer
      else { return nil }
      return Data(bytes: pointer, count: size)
    }
  }
}

// MARK: - Transport

/// A one-way byte pipe to the iPad. `pendingBytes` lets the encoder drop frames instead of
/// building a backlog when the connection is slower than the camera.
class LinkPipe: @unchecked Sendable {
  let name: String
  private let pending = Atomic<Int>(0)
  /// Written one message at a time from here, so a control message (anything but format or
  /// frame) can overtake the video still waiting, never the one already being written. At most
  /// one `.follow`, one full Mac status and one meter-only status wait at a time.
  private let backlog = Mutex((control: [(data: Data, key: UInt8)](), video: [Data](), writing: false))
  /// Queued bytes above which the encoder drops a frame. Lower while the voice relay runs, so its
  /// word messages are never far behind.
  let videoLimit = Atomic<Int>(3_000_000)
  // Not Mutex: its inout access to a closure re-wraps the stored value on every read, so after
  // thousands of reads (one per received chunk) calling it overflowed the stack.
  private let handlerLock = NSLock()
  private var closeHandler: (@Sendable () -> Void)?
  private var messageHandler: (@Sendable (CameraLink.Message) -> Void)?
  private let reader = Mutex(CameraLink.Reader())
  var pendingBytes: Int { pending.load(ordering: .relaxed) }
  /// Frames queued and not yet being written.
  var videoFramesWaiting: Int {
    backlog.withLock { $0.video.reduce(0) { $0 + ($1.count > 4 && $1[$1.startIndex + 4] == 3 ? 1 : 0) } }
  }
  var onClose: (@Sendable () -> Void)? {
    get { handlerLock.withLock { closeHandler } }
    set { handlerLock.withLock { closeHandler = newValue } }
  }
  /// What the iPad sends back, from `startReading` on.
  var onMessage: (@Sendable (CameraLink.Message) -> Void)? {
    get { handlerLock.withLock { messageHandler } }
    set { handlerLock.withLock { messageHandler = newValue } }
  }

  init(name: String) { self.name = name }
  /// Writes one message to the transport and calls `done` once it has gone (or failed).
  func write(_ data: Data, done: @escaping @Sendable () -> Void) { done() }
  func close() {}
  func startReading() {}

  /// Commands sent this way carry their coalescing key, so nothing is decoded again to find it.
  final func send(_ command: PadRemote.Command) {
    send(CameraLink.Message.command(command).encoded(), key: Self.coalescingKey(command))
  }

  /// Raw messages never replace one another.
  final func send(_ data: Data) { send(data, key: 0) }

  private func send(_ data: Data, key: UInt8) {
    queued(data.count)
    // Length, then the kind byte: format (2) and frame (3) are the picture, the rest is control.
    let kind = data.count > 4 ? data[data.startIndex + 4] : 0
    let replaced = backlog.withLock { backlog -> Int? in
      if kind == 2 || kind == 3 { backlog.video.append(data); return nil }
      // A word still waiting is out of date once a newer one arrives. The newer one goes to the
      // tail, so a pause or play sent between them is never overtaken by it.
      var dropped: Int?
      if key != 0, let index = backlog.control.firstIndex(where: { $0.key == key }) {
        dropped = backlog.control.remove(at: index).data.count
      }
      backlog.control.append((data, key))
      return dropped
    }
    if let replaced { sent(replaced) }
    pump()
  }

  private static func coalescingKey(_ command: PadRemote.Command) -> UInt8 {
    switch command {
    case .follow: return 1
    case .macStatus(let status):
      // Frequent meter readings must not evict a pending source/controls update.
      return status.micLevelDB != nil && status == .init(micLevelDB: status.micLevelDB) ? 3 : 2
    default: return 0
    }
  }

  private func pump() {
    let next = backlog.withLock { backlog -> Data? in
      guard !backlog.writing else { return nil }
      guard let data = backlog.control.isEmpty ? (backlog.video.isEmpty ? nil : backlog.video.removeFirst()) : backlog.control.removeFirst().data
      else { return nil }
      backlog.writing = true
      return data
    }
    guard let next else { return }
    write(next) { [self] in
      sent(next.count)
      backlog.withLock { $0.writing = false }
      pump()
    }
  }

  /// Hands whole messages to `onMessage`; false when the bytes make no sense and the pipe
  /// should close.
  func received(_ bytes: Data) -> Bool {
    guard let messages = try? reader.withLock({ try $0.append(bytes) }) else { return false }
    let handler = onMessage
    for message in messages { handler?(message) }
    return true
  }

  func queued(_ count: Int) { pending.add(count, ordering: .relaxed) }
  func sent(_ count: Int) { pending.subtract(count, ordering: .relaxed) }
  func closed() { onClose?() }
}

/// The usbmuxd tunnel: a plain socket written from one serial queue and read on its own thread.
final class SocketPipe: LinkPipe, @unchecked Sendable {
  private let socket: Int32
  private let queue = DispatchQueue(label: "VideoPrompter.ipadlink.usb", qos: .userInteractive)
  /// The writing queue holds the socket, and so does the reading thread once it starts. The last
  /// to let go closes it, so neither ever touches a descriptor already closed and reused.
  private let state = Mutex((open: true, holders: 1))

  init(socket: Int32, name: String) {
    self.socket = socket
    super.init(name: name)
  }

  override func write(_ data: Data, done: @escaping @Sendable () -> Void) {
    queue.async { [self] in
      defer { done() }
      guard state.withLock({ $0.open }) else { return }
      if !USBMux.writeAll(socket, data) { shut() }
    }
  }

  override func close() {
    // Unblocks a write stuck on an iPad that stopped reading, and the reading thread; the queue
    // then lets go of the socket.
    state.withLock { if $0.open { Darwin.shutdown(socket, SHUT_RDWR) } }
    queue.async { [self] in shut() }
  }

  override func startReading() {
    guard state.withLock({ state in
      guard state.open else { return false }
      state.holders += 1
      return true
    }) else { return }
    Thread.detachNewThread { [self] in
      var buffer = [UInt8](repeating: 0, count: 65_536)
      while true {
        let count = Darwin.read(socket, &buffer, buffer.count)
        if count < 0, errno == EINTR { continue }
        guard count > 0, received(Data(buffer[0..<count])) else { break }
      }
      close()
      release()
    }
  }

  private func shut() {
    guard state.withLock({ state in
      defer { state.open = false }
      if state.open { Darwin.shutdown(socket, SHUT_RDWR) }
      return state.open
    }) else { return }
    release()
    closed()
  }

  private func release() {
    state.withLock { state in
      state.holders -= 1
      if state.holders == 0 { Darwin.close(socket) }
    }
  }
}

/// The Wi-Fi connection to an iPad found with Bonjour.
final class NetworkPipe: LinkPipe, @unchecked Sendable {
  private let connection: NWConnection

  private init(_ connection: NWConnection) {
    self.connection = connection
    super.init(name: "Wi-Fi")
  }

  enum Outcome {
    case opened(NetworkPipe)
    /// The TLS handshake failed: the codes do not match.
    case refused
    case unreachable
  }

  static func open(_ endpoint: NWEndpoint, code: String) async -> Outcome {
    let connection = NWConnection(to: endpoint, using: CameraLinkSecurity.parameters(code: code))
    let state = await withCheckedContinuation { (continuation: CheckedContinuation<State, Never>) in
      let once = Once(continuation)
      connection.stateUpdateHandler = { state in
        switch state {
        case .ready: once.finish(.ready)
        case .failed(.tls), .waiting(.tls): once.finish(.refused)
        case .failed, .cancelled, .waiting: once.finish(.unreachable)
        default: break
        }
      }
      connection.start(queue: DispatchQueue(label: "VideoPrompter.ipadlink.wifi"))
      DispatchQueue.global().asyncAfter(deadline: .now() + 3) { once.finish(.unreachable) }
    }
    guard state == .ready else {
      connection.cancel()
      return state == .refused ? .refused : .unreachable
    }
    let pipe = NetworkPipe(connection)
    connection.stateUpdateHandler = { [weak pipe] state in
      switch state {
      case .waiting: pipe?.close()
      case .failed, .cancelled: pipe?.closed()
      default: break
      }
    }
    return .opened(pipe)
  }

  private enum State { case ready, refused, unreachable }

  /// Resumes the continuation with the first answer only: ready, failed or timed out.
  private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<State, Never>?
    init(_ continuation: CheckedContinuation<State, Never>) { self.continuation = continuation }
    func finish(_ value: State) {
      let waiting = lock.withLock {
        defer { continuation = nil }
        return continuation
      }
      waiting?.resume(returning: value)
    }
  }

  override func write(_ data: Data, done: @escaping @Sendable () -> Void) {
    connection.send(content: data, completion: .contentProcessed { [weak self] error in
      if error != nil { self?.connection.cancel() }
      done()
    })
  }

  override func close() { connection.cancel() }

  override func startReading() {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
      guard let self else { return }
      if let data, !data.isEmpty, !self.received(data) { return self.connection.cancel() }
      if isComplete || error != nil { self.connection.cancel() } else { self.startReading() }
    }
  }
}

/// The client side of usbmuxd's plist protocol, as libimobiledevice and Peertalk speak it: a
/// 16-byte little-endian header (length, version 1, type 8 for a plist, tag), then an XML plist.
enum USBMux {
  static let socketPath = "/var/run/usbmuxd"

  static func openSocket() -> Int32? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let path = Array(socketPath.utf8CString)
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
      for (index, byte) in path.prefix(buffer.count - 1).enumerated() { buffer[index] = UInt8(bitPattern: byte) }
    }
    let connected = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    guard connected == 0 else {
      Darwin.close(fd)
      return nil
    }
    return fd
  }

  static func request(_ type: String, _ extra: [String: Any] = [:]) -> [String: Any] {
    extra.merging([
      "MessageType": type, "ClientVersionString": "VideoPrompter", "ProgName": "VideoPrompter",
    ]) { a, _ in a }
  }

  static func write(_ message: [String: Any], to fd: Int32, tag: UInt32 = 1) -> Bool {
    guard let body = try? PropertyListSerialization.data(fromPropertyList: message, format: .xml, options: 0) else {
      return false
    }
    var packet = Data()
    for field in [UInt32(16 + body.count), 1, 8, tag] {
      Swift.withUnsafeBytes(of: field.littleEndian) { packet.append(contentsOf: $0) }
    }
    packet.append(body)
    return writeAll(fd, packet)
  }

  static func read(from fd: Int32) -> [String: Any]? {
    guard let header = readExactly(fd, 16) else { return nil }
    let length = header.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
    guard length >= 16, length < 1 << 20, let body = readExactly(fd, Int(length) - 16) else { return nil }
    return (try? PropertyListSerialization.propertyList(from: body, format: nil)) as? [String: Any]
  }

  static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { buffer in
      var offset = 0
      while offset < buffer.count {
        let written = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
        if written < 0 {
          if errno == EINTR { continue }
          return false
        }
        offset += written
      }
      return true
    }
  }

  static func readExactly(_ fd: Int32, _ count: Int) -> Data? {
    var data = Data(count: count)
    let ok = data.withUnsafeMutableBytes { buffer in
      var offset = 0
      while offset < count {
        let got = Darwin.read(fd, buffer.baseAddress! + offset, count - offset)
        if got < 0, errno == EINTR { continue }
        guard got > 0 else { return false }
        offset += got
      }
      return true
    }
    return ok ? data : nil
  }

  /// Bound only the usbmuxd handshake; the established stream waits normally for frames.
  static func handshakeTimeout(on fd: Int32, seconds: Int) {
    var timeout = timeval(tv_sec: seconds, tv_usec: 0)
    for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
      setsockopt(fd, SOL_SOCKET, option, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }
  }

  /// A socket tunnelled to `port` on the device, or nil when the device refuses (nothing is
  /// listening there) or usbmuxd is not reachable.
  static func connect(device: Int, port: UInt16) async -> Int32? {
    await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        guard let fd = openSocket() else { return continuation.resume(returning: nil) }
        handshakeTimeout(on: fd, seconds: 3)
        let message = request("Connect", ["DeviceID": device, "PortNumber": Int(port.bigEndian)])
        guard write(message, to: fd), let reply = read(from: fd), reply["Number"] as? Int == 0 else {
          Darwin.close(fd)
          return continuation.resume(returning: nil)
        }
        handshakeTimeout(on: fd, seconds: 0)
        continuation.resume(returning: fd)
      }
    }
  }
}

/// Keeps a usbmuxd "Listen" open and reports the devices attached over USB. Wi-Fi sync devices
/// are left out: the Wi-Fi path finds those through Bonjour instead.
final class USBMuxListener: @unchecked Sendable {
  private let onChange: @Sendable ([Int]) -> Void
  private let socket = Mutex<(fd: Int32?, stopped: Bool)>((nil, false))

  init(onChange: @escaping @Sendable ([Int]) -> Void) { self.onChange = onChange }

  func start() {
    Thread.detachNewThread { [self] in
      while !socket.withLock({ $0.stopped }) {
        listen()
        onChange([])
        // usbmuxd can restart independently of the app. Never leave discovery latched off.
        for _ in 0..<20 {
          if socket.withLock({ $0.stopped }) { return }
          Thread.sleep(forTimeInterval: 0.1)
        }
      }
    }
  }

  private func listen() {
    guard let fd = USBMux.openSocket() else { return }
    // Only this thread closes the socket, after unpublishing it, so `stop` never shuts a
    // reused descriptor. A `stop` that came first leaves nothing listening.
    defer { Darwin.close(fd) }
    guard socket.withLock({ state in
      guard !state.stopped else { return false }
      state.fd = fd
      return true
    }) else { return }
    defer { socket.withLock { $0.fd = nil } }
    guard USBMux.write(USBMux.request("Listen"), to: fd) else { return }
    var devices: [Int] = []
    while let message = USBMux.read(from: fd) {
      let id = message["DeviceID"] as? Int
      switch message["MessageType"] as? String {
      case "Attached":
        let properties = message["Properties"] as? [String: Any]
        if let id, properties?["ConnectionType"] as? String == "USB", !devices.contains(id) { devices.append(id) }
      case "Detached":
        devices.removeAll { $0 == id }
      default:
        continue
      }
      onChange(devices)
    }
  }

  func stop() {
    // Shutting the socket ends the read loop, and its thread closes it.
    socket.withLock { state in
      state.stopped = true
      if let fd = state.fd { Darwin.shutdown(fd, SHUT_RDWR) }
    }
  }
}
#endif
