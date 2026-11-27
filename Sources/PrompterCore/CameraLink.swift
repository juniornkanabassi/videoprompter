import Combine
import Foundation

/// The Mac sends its camera to the iPad over this, H.264 from VideoToolbox, and drives the iPad's
/// presenter; the iPad answers with what it shows. Framed so either end can read it off a byte
/// stream. Over USB-C the stream is a usbmuxd tunnel to `usbPort` on the iPad; on Wi-Fi it is a
/// Bonjour TCP connection. Both carry the same messages.
///
/// Each message is a four-byte big-endian length, then a one-byte kind, then the payload. The
/// length counts the kind and the payload.
public enum CameraLink {
  /// The iPad listens here on its loopback interface; usbmuxd forwards the Mac's connection to it.
  public static let usbPort: UInt16 = 47_417
  /// The Bonjour service type the iPad advertises for the Wi-Fi link.
  public static let bonjourType = "_vpcamera._tcp"
  /// 2 added `command` and `state`. An iPad sends `state` only to a Mac that said 2 or more.
  /// 3 added script transfer, look, presets, countdown and the Mac voice relay; every new field
  /// is Optional or a new command, so a v2 Mac and a v3 iPad (or the reverse) still talk.
  /// 4: an iPad leaves an unchanged script text out of `state` for a Mac that said 4 or more
  /// (`StateOutbox`, `State.restoreText`).
  public static let protocolVersion = 4
  /// Nothing legitimate comes close: a 1080p key frame is well under 2 MB.
  public static let maximumMessage = 16 * 1024 * 1024
  /// A version 3 Mac sends its status many times a second, so this long without a word means it has gone
  /// (slept, lost Wi-Fi, cable stalled) even if the socket never closes.
  public static let idleTimeout: TimeInterval = 8

  /// What the iPad acts on from a connected Mac: nothing before its hello. The USB-C port is plain
  /// loopback with no pairing key, so a Mac from before version 3 cannot push scripts or rename the iPad over it.
  public static func iPadAccepts(_ message: Message, greeted: Bool, peerVersion: Int, overWiFi: Bool) -> Bool {
    if case .hello = message { return true }
    guard greeted else { return false }
    switch message {
    case .command(.sendScript), .command(.rename): return overWiFi || peerVersion >= 3
    default: return true
    }
  }

  public enum Message: Equatable, Sendable {
    /// First on every connection: the Mac's name, shown on the iPad, and the protocol version.
    case hello(name: String, version: Int)
    /// The picture's size and the H.264 parameter sets (SPS then PPS), before the first frame
    /// and again whenever they change. None means the Mac stopped sending its camera but stays
    /// connected to control the iPad.
    case format(width: Int, height: Int, parameterSets: [Data])
    /// One encoded frame: NAL units each with a four-byte length (AVCC), as VideoToolbox writes
    /// them. `time` is the capture time in microseconds.
    case frame(time: UInt64, keyFrame: Bool, data: Data)
    /// The Mac has stopped sending; the iPad goes back to its own source.
    case goodbye
    /// Mac to iPad: do this in the presenter.
    case command(PadRemote.Command)
    /// iPad to Mac: what the iPad shows, after each change.
    case state(PadRemote.State)

    var kind: UInt8 {
      switch self {
      case .hello: 1
      case .format: 2
      case .frame: 3
      case .goodbye: 4
      case .command: 5
      case .state: 6
      }
    }

    public func encoded() -> Data {
      var payload = Data()
      switch self {
      case .hello(let name, let version):
        payload.append(UInt32(version))
        payload.append(Data(name.utf8))
      case .format(let width, let height, let sets):
        payload.append(UInt32(width))
        payload.append(UInt32(height))
        payload.append(UInt8(sets.count))
        for set in sets {
          payload.append(UInt16(set.count))
          payload.append(set)
        }
      case .frame(let time, let keyFrame, let data):
        payload.append(time)
        payload.append(UInt8(keyFrame ? 1 : 0))
        payload.append(data)
      case .goodbye:
        break
      case .command(let command):
        payload = (try? JSONEncoder().encode(command)) ?? Data()
      case .state(let state):
        payload = (try? JSONEncoder().encode(state)) ?? Data()
      }
      var message = Data()
      message.append(UInt32(payload.count + 1))
      message.append(kind)
      message.append(payload)
      return message
    }
  }

  public enum ReadError: Error, Equatable {
    case tooLong(Int)
    case malformed(kind: UInt8)
  }

  /// Collects bytes as they arrive and hands back whole messages. Unknown kinds are skipped, so a
  /// newer Mac can add messages without breaking an older iPad.
  public struct Reader: Sendable {
    private var buffer = Data()
    public init() {}

    public mutating func append(_ bytes: Data) throws -> [Message] {
      buffer.append(bytes)
      var messages: [Message] = []
      while buffer.count >= 4 {
        let start = buffer.startIndex
        let length = Int(buffer.readUInt32(at: start))
        guard length >= 1, length <= CameraLink.maximumMessage else { throw ReadError.tooLong(length) }
        guard buffer.count >= 4 + length else { break }
        let kind = buffer[start + 4]
        let payload = buffer.subdata(in: (start + 5)..<(start + 4 + length))
        buffer.removeSubrange(start..<(start + 4 + length))
        if let message = try Self.decode(kind: kind, payload: payload) { messages.append(message) }
      }
      return messages
    }

    static func decode(kind: UInt8, payload p: Data) throws -> Message? {
      let s = p.startIndex
      switch kind {
      case 1:
        guard p.count >= 4 else { throw ReadError.malformed(kind: kind) }
        let name = String(decoding: p[(s + 4)...], as: UTF8.self)
        return .hello(name: name, version: Int(p.readUInt32(at: s)))
      case 2:
        guard p.count >= 9 else { throw ReadError.malformed(kind: kind) }
        var at = s + 9
        var sets: [Data] = []
        for _ in 0..<Int(p[s + 8]) {
          guard at + 2 <= p.endIndex else { throw ReadError.malformed(kind: kind) }
          let count = Int(p.readUInt16(at: at))
          at += 2
          guard at + count <= p.endIndex else { throw ReadError.malformed(kind: kind) }
          sets.append(p.subdata(in: at..<(at + count)))
          at += count
        }
        return .format(width: Int(p.readUInt32(at: s)), height: Int(p.readUInt32(at: s + 4)), parameterSets: sets)
      case 3:
        guard p.count >= 9 else { throw ReadError.malformed(kind: kind) }
        return .frame(time: p.readUInt64(at: s), keyFrame: p[s + 8] != 0, data: p.subdata(in: (s + 9)..<p.endIndex))
      case 4:
        return .goodbye
      // JSON, so a newer Mac's command an older iPad cannot read is skipped, not fatal.
      case 5:
        return (try? JSONDecoder().decode(PadRemote.Command.self, from: p)).map(Message.command)
      case 6:
        return (try? JSONDecoder().decode(PadRemote.State.self, from: p)).map(Message.state)
      default:
        return nil
      }
    }
  }
}

/// The Mac's remote for the iPad's presenter, carried by `CameraLink`.
public enum PadRemote {
  public enum Command: Codable, Equatable, Sendable {
    /// Opens a script from `State.scripts` in the presenter.
    case present(UUID)
    case close
    case play
    case pause
    case backToStart
    case nextPassage
    case previousPassage
    /// A word number from 1, as `State.word` counts them.
    case seek(word: Int)
    /// "Voice" or "Manual".
    case mode(String)
    /// Manual speed in words per minute, 20 to 300.
    case speed(Int)
    /// Version 3: a script from the Mac's library.
    case sendScript(Transfer)
    case look(Look)
    /// Apply a preset by name; the iPad keeps its own mirroring and microphone.
    case preset(String)
    /// The Manual countdown in seconds: 0, 3 or 5.
    case startDelay(Int)
    /// "iPad" or "Mac": whose microphone the Voice mode follows.
    case voiceSource(String)
    case follow(Follow)
    case editing(Bool)
    case pictureMode(PictureMode)
    case picturePriority(PicturePriority)
    case cleanScreen(Bool)
    /// A missing destination preserves the original Mac-source command on older peers.
    case selectCamera(String, onIPad: Bool? = nil)
    case cameraOn(Bool)
    case selectMicrophone(String, onIPad: Bool? = nil)
    /// Capability-gated iPad request: nil hands voice back to the iPad; empty UID uses system default.
    case macMicrophone(String?)
    case microphoneChannel(String)
    case microphoneMeter(Bool)
    case micOn(Bool)
    /// Mac to iPad. Optional fields are partial updates.
    case macStatus(MacStatus)
    case cameraGuides(Guides)
    case rename(String)
    case microphoneLevel(Double)
  }

  /// Optional fields leave an older peer's existing settings untouched.
  public struct Guides: Codable, Equatable, Sendable {
    public var zebras: Bool?
    public var falseColour: Bool?
    public var thirds: Bool?
    public var centre: Bool?
    public var marker: String?
    public var exposureKey: Bool?
    public var rotation: Int?
    /// Exposure settings (raw values of `CameraGuides`' enums). Level and skin level 0...100,
    /// zebra range 0...10 (0 is "Limit": the level and above), skin range 1...10. The receiver clamps.
    public var zebraPurpose: String?
    public var zebraLevel: Int?
    public var zebraRange: Int?
    public var skinTone: String?
    public var skinLevel: Int?
    public var skinRange: Int?
    public var greyCardCheck: Bool?
    /// Switch between a band (true) and Limit (false) alone, so the receiver restores that mode's saved values.
    public var zebraRangeMode: Bool?
    /// Framing extras, as in the Mac's Guides tab: the centre dot instead of the cross, the guide colour ("#RRGGBB"),
    /// guide strength and the darkening outside the frame marker (both 0...100 per cent). The receiver clamps.
    public var centreDot: Bool?
    public var guideColour: String?
    public var guideStrength: Int?
    public var shade: Int?
    public init(zebras: Bool? = nil, falseColour: Bool? = nil, thirds: Bool? = nil,
      centre: Bool? = nil, marker: String? = nil, exposureKey: Bool? = nil, rotation: Int? = nil,
      zebraPurpose: String? = nil, zebraLevel: Int? = nil, zebraRange: Int? = nil,
      skinTone: String? = nil, skinLevel: Int? = nil, skinRange: Int? = nil, greyCardCheck: Bool? = nil,
      zebraRangeMode: Bool? = nil, centreDot: Bool? = nil, guideColour: String? = nil, guideStrength: Int? = nil,
      shade: Int? = nil) {
      self.zebras = zebras; self.falseColour = falseColour; self.thirds = thirds
      self.centre = centre; self.marker = marker; self.exposureKey = exposureKey; self.rotation = rotation
      self.zebraPurpose = zebraPurpose; self.zebraLevel = zebraLevel; self.zebraRange = zebraRange
      self.skinTone = skinTone; self.skinLevel = skinLevel; self.skinRange = skinRange
      self.greyCardCheck = greyCardCheck; self.zebraRangeMode = zebraRangeMode
      self.centreDot = centreDot; self.guideColour = guideColour; self.guideStrength = guideStrength; self.shade = shade
    }
  }

  public enum PictureMode: String, Codable, CaseIterable, Sendable {
    case off, behindScript, monitorOnly
  }
  public enum PicturePriority: String, Codable, CaseIterable, Sendable {
    case realTime720p, sharper1080p
    public var longSide: Int { self == .realTime720p ? 1280 : 1920 }
    public func bitRate(overUSB: Bool) -> Int {
      if overUSB { return self == .realTime720p ? 6_000_000 : 10_000_000 }
      return self == .realTime720p ? 4_000_000 : 7_000_000
    }
  }
  public enum RecordingState: String, Codable, Sendable { case recording, standby, unknown }
  public struct Source: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var connection: String?
    public var width: Int?
    public var height: Int?
    public var fps: Double?
    public var channels: Int?
    public var sampleRate: Double?
    public init(id: String, name: String, connection: String? = nil, width: Int? = nil, height: Int? = nil,
      fps: Double? = nil, channels: Int? = nil, sampleRate: Double? = nil) {
      self.id = id; self.name = name; self.connection = connection; self.width = width; self.height = height
      self.fps = fps; self.channels = channels; self.sampleRate = sampleRate
    }
    public var detail: String {
      var parts = [connection].compactMap { $0 }
      if let width, let height { parts.append("\(width) × \(height)") }
      if let fps, fps.isFinite, fps > 0 { parts.append(String(format: "%.0fp", fps)) }
      if let channels { parts.append("\(channels) \(channels == 1 ? "channel" : "channels")") }
      if let sampleRate, sampleRate.isFinite, sampleRate > 0 { parts.append(String(format: "%.1f kHz", sampleRate / 1000)) }
      return parts.joined(separator: " · ")
    }
  }
  public struct MacStatus: Codable, Equatable, Sendable {
    public var supportsMicSelection: Bool?
    public var microphoneChannel: String?
    public var cameras: [Source]?
    /// Nil leaves selection unchanged; a supplied list that omits it clears it.
    public var selectedCamera: String?
    public var cameraRotation: Int?
    public var cameraMirrored: Bool?
    public var cameraOn: Bool?
    public var microphones: [Source]?
    /// Nil leaves selection unchanged; a supplied list that omits it clears it.
    public var selectedMicrophone: String?
    public var micOn: Bool?
    public var recording: RecordingState?
    public var displayName: String?
    /// "USB-C" or "Wi-Fi".
    public var connectionKind: String?
    /// Finite dBFS, clamped to -60...0. Nil means no sample in this update.
    public var micLevelDB: Double?
    /// Frames skipped by the Mac encoder since the current picture started.
    public var framesSkipped: Int?
    public init(cameras: [Source]? = nil, selectedCamera: String? = nil, cameraOn: Bool? = nil,
      microphones: [Source]? = nil, selectedMicrophone: String? = nil, micOn: Bool? = nil,
      recording: RecordingState? = nil, displayName: String? = nil, connectionKind: String? = nil,
      micLevelDB: Double? = nil, framesSkipped: Int? = nil, supportsMicSelection: Bool? = nil, microphoneChannel: String? = nil, cameraRotation: Int? = nil, cameraMirrored: Bool? = nil) {
      self.cameraMirrored = cameraMirrored
      self.cameraRotation = cameraRotation
      self.supportsMicSelection = supportsMicSelection; self.microphoneChannel = microphoneChannel
      self.cameras = cameras; self.selectedCamera = selectedCamera; self.cameraOn = cameraOn
      self.microphones = microphones; self.selectedMicrophone = selectedMicrophone; self.micOn = micOn
      self.recording = recording; self.displayName = displayName; self.connectionKind = connectionKind
      self.micLevelDB = micLevelDB; self.framesSkipped = framesSkipped
    }
  }

  /// Mac to iPad script transfer. `basis` is the fingerprint (`MarkdownLibrary.fingerprint`) of
  /// the text the Mac last sent for this `macID`, nil on the first send.
  public struct Transfer: Codable, Equatable, Sendable {
    public var macID: UUID
    public var title: String
    public var markdown: String
    public var basis: String?
    public var present: Bool
    public init(macID: UUID, title: String, markdown: String, basis: String? = nil, present: Bool = false) {
      self.macID = macID; self.title = title; self.markdown = markdown; self.basis = basis; self.present = present
    }
    /// Beyond these the iPad ignores the transfer.
    public static let maximumMarkdownBytes = 2 * 1024 * 1024
    public static let maximumTitleLength = 200
  }

  /// A partial look update: nil leaves the value as it is. The iPad repairs out-of-range values.
  public enum CleanLook: String, Codable, CaseIterable, Sendable {
    case pictureOnly, pictureAndScript, scriptOnly
    public var title: String {
      switch self {
      case .pictureOnly: return "Picture only"
      case .pictureAndScript: return "Picture and script"
      case .scriptOnly: return "Script only"
      }
    }
    public var description: String {
      switch self {
      case .pictureOnly: return "Clean camera feed. No text, no guides."
      case .pictureAndScript: return "Feed with the script, guides and band."
      case .scriptOnly: return "Hides the picture. Was Focus."
      }
    }
    public var showsPicture: Bool { self != .scriptOnly }
    public var showsScript: Bool { self != .pictureOnly }
    public var showsGuides: Bool { self == .pictureAndScript }
  }

  public struct Look: Codable, Equatable, Sendable {
    public var horizontalMirror: Bool?
    public var verticalMirror: Bool?
    public var fontSize: Double?
    public var textWidth: Double?
    public var lineSpacing: Double?
    public var guideFraction: Double?
    public var fontName: String?
    public var fontWeight: String?
    public var textColorHex: String?
    public var textOpacity: Double?
    public var paragraphSpacing: Double?
    public var alignment: String?
    public var showCues: Bool?
    public var scriptVisible: Bool?
    public var presenterSetup: Bool?
    public var readingBandOpacity: Double?
    public var videoDimming: Double?
    public var focusMode: Bool?
    public var cleanLook: CleanLook?
    public var keepMicMeter: Bool?
    public init(
      horizontalMirror: Bool? = nil, verticalMirror: Bool? = nil, fontSize: Double? = nil,
      textWidth: Double? = nil, lineSpacing: Double? = nil, guideFraction: Double? = nil,
      fontName: String? = nil, fontWeight: String? = nil, textColorHex: String? = nil,
      textOpacity: Double? = nil, paragraphSpacing: Double? = nil, alignment: String? = nil, showCues: Bool? = nil,
      scriptVisible: Bool? = nil, presenterSetup: Bool? = nil, focusMode: Bool? = nil,
      readingBandOpacity: Double? = nil, videoDimming: Double? = nil,
      cleanLook: CleanLook? = nil, keepMicMeter: Bool? = nil
    ) {
      self.cleanLook = cleanLook; self.keepMicMeter = keepMicMeter
      self.readingBandOpacity = readingBandOpacity; self.videoDimming = videoDimming
      self.horizontalMirror = horizontalMirror; self.verticalMirror = verticalMirror
      self.fontSize = fontSize; self.textWidth = textWidth; self.lineSpacing = lineSpacing
      self.guideFraction = guideFraction
      self.fontName = fontName; self.fontWeight = fontWeight; self.textColorHex = textColorHex
      self.textOpacity = textOpacity; self.paragraphSpacing = paragraphSpacing
      self.alignment = alignment; self.showCues = showCues
      self.scriptVisible = scriptVisible; self.presenterSetup = presenterSetup; self.focusMode = focusMode
    }
  }

  /// The Mac's voice relay: the last confirmed spoken token (0-based, as
  /// `SessionStore.lastConfirmedTokenIndex`) of the script with this fingerprint, valid only for
  /// the iPad `seekRevision` it names.
  public struct Follow: Codable, Equatable, Sendable {
    public var confirmed: Int
    public var fingerprint: String
    public var seekRevision: Int
    public init(confirmed: Int, fingerprint: String, seekRevision: Int) {
      self.confirmed = confirmed; self.fingerprint = fingerprint; self.seekRevision = seekRevision
    }
  }

  public struct Script: Codable, Equatable, Sendable {
    public var id: UUID
    public var title: String
    /// Version 3: the Mac library script this one was sent from, and the fingerprint of its text.
    public var macID: UUID?
    public var fingerprint: String?
    public init(id: UUID, title: String, macID: UUID? = nil, fingerprint: String? = nil) {
      self.id = id; self.title = title; self.macID = macID; self.fingerprint = fingerprint
    }
  }

  public struct State: Codable, Equatable, Sendable {
    /// Older peers report Focus independently of Clean.
    public var activeCleanLook: CleanLook? {
      if cleanScreen == true { return look?.cleanLook ?? (look?.focusMode == true ? .scriptOnly : .pictureOnly) }
      if look?.cleanLook == nil && look?.focusMode == true && look?.presenterSetup != true { return .scriptOnly }
      return nil
    }
    public var scripts: [Script]
    /// The script in the presenter, if it is open.
    public var presenting: UUID?
    /// The script selected in the library, which may differ from the presenter.
    public var selectedID: UUID?
    public var running: Bool
    public var mode: String
    public var speed: Int
    /// The reading position from 1, and the script's length in words; 0 when nothing is open.
    public var word: Int
    public var words: Int
    /// Version 3, all Optional: the iPad's `CameraLink.protocolVersion`, its full current look,
    /// preset names, countdown, voice source, the open script's `SessionStore.seekRevision` and
    /// the fingerprint of its text.
    public var version: Int?
    public var look: Look?
    public var presets: [String]?
    public var startDelay: Int?
    public var countdownRemaining: Int?
    public var voiceSource: String?
    public var seekRevision: Int?
    public var fingerprint: String?
    public var editing: Bool?
    /// Why the last remote action was rejected, cleared when editing ends.
    public var rejectionReason: String?
    public var pictureMode: PictureMode?
    public var picturePriority: PicturePriority?
    public var cleanScreen: Bool?
    public var micOn: Bool?
    public var macStatus: MacStatus?
    /// The microphone choices for the active voice source.
    public var microphoneSources: [Source]?
    public var selectedMicrophone: String?
    /// Local lists stay available when the selected source is on the Mac.
    public var localCameras: [Source]?
    public var localMicrophones: [Source]?
    public var localCameraID: String?
    public var localCameraOn: Bool?
    public var cameraUsesMac: Bool?
    public var deviceName: String?
    public var appVersion: String?
    public var scriptPreview: String?
    /// Full presented script for a local replica, including scripts created on the iPad.
    public var markdown: String?
    /// The presenter shows the camera alone, with no script (`presenting` is nil then).
    public var cameraOnly: Bool?
    /// Older iPads only report changes; apply a liveness timeout only when they promise replies.
    public var guides: Guides?
    public var micLevelDB: Double?
    public var linkHeartbeat: Bool?
    /// The open script's resolved `ScriptLanguage` raw value: word numbers count tokens in that language
    /// (numbers expand differently), so the Mac must parse the text the same way. Nil from older iPads.
    public var language: String?
    public init(
      scripts: [Script], presenting: UUID?, running: Bool, mode: String, speed: Int, word: Int, words: Int,
      version: Int? = nil, look: Look? = nil, presets: [String]? = nil, startDelay: Int? = nil, countdownRemaining: Int? = nil,
      voiceSource: String? = nil, seekRevision: Int? = nil, fingerprint: String? = nil,
      editing: Bool? = nil, rejectionReason: String? = nil, pictureMode: PictureMode? = nil,
      picturePriority: PicturePriority? = nil, cleanScreen: Bool? = nil, micOn: Bool? = nil,
      macStatus: MacStatus? = nil, microphoneSources: [Source]? = nil, selectedMicrophone: String? = nil,
      selectedID: UUID? = nil, deviceName: String? = nil, appVersion: String? = nil, scriptPreview: String? = nil,
      cameraOnly: Bool? = nil, linkHeartbeat: Bool? = nil, markdown: String? = nil,
      guides: Guides? = nil, micLevelDB: Double? = nil,
      localCameras: [Source]? = nil, localMicrophones: [Source]? = nil,
      localCameraID: String? = nil, localCameraOn: Bool? = nil, cameraUsesMac: Bool? = nil,
      language: String? = nil
    ) {
      self.language = language
      self.localCameras = localCameras; self.localMicrophones = localMicrophones
      self.localCameraID = localCameraID; self.localCameraOn = localCameraOn
      self.cameraUsesMac = cameraUsesMac
      self.deviceName = deviceName; self.appVersion = appVersion; self.scriptPreview = scriptPreview
      self.cameraOnly = cameraOnly; self.markdown = markdown
      self.guides = guides; self.micLevelDB = micLevelDB
      self.linkHeartbeat = linkHeartbeat
      self.scripts = scripts; self.presenting = presenting; self.selectedID = selectedID; self.running = running
      self.mode = mode; self.speed = speed; self.word = word; self.words = words
      self.version = version; self.look = look; self.presets = presets; self.startDelay = startDelay
      self.countdownRemaining = countdownRemaining
      self.voiceSource = voiceSource; self.seekRevision = seekRevision; self.fingerprint = fingerprint
      self.editing = editing; self.rejectionReason = rejectionReason; self.pictureMode = pictureMode
      self.picturePriority = picturePriority; self.cleanScreen = cleanScreen; self.micOn = micOn
      self.macStatus = macStatus
      self.microphoneSources = microphoneSources; self.selectedMicrophone = selectedMicrophone
    }
  }
}

extension Data {
  fileprivate mutating func append<T: FixedWidthInteger>(_ value: T) {
    Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
  }
  fileprivate func readUInt16(at index: Index) -> UInt16 {
    self[index..<(index + 2)].reduce(0) { $0 << 8 | UInt16($1) }
  }
  fileprivate func readUInt32(at index: Index) -> UInt32 {
    self[index..<(index + 4)].reduce(0) { $0 << 8 | UInt32($1) }
  }
  fileprivate func readUInt64(at index: Index) -> UInt64 {
    self[index..<(index + 8)].reduce(0) { $0 << 8 | UInt64($1) }
  }
}

extension PadRemote.State {
  /// The same state as far as the Mac is concerned: the meter also travels on its own, as `.microphoneLevel`.
  public func sameIgnoringMeter(_ other: PadRemote.State?) -> Bool {
    var mine = self, theirs = other
    mine.micLevelDB = nil
    theirs?.micLevelDB = nil
    return mine == theirs
  }

  /// On the Mac: a protocol 4 iPad leaves out the text it already sent on this connection.
  /// `last` is the text last received on it; an open script always has a fingerprint.
  public mutating func restoreText(_ last: inout String?) {
    if markdown == nil, fingerprint != nil { markdown = last } else { last = markdown }
  }
}

/// The iPad's states to the Mac: one written at a time, only the newest waits, so a slow Wi-Fi
/// link never builds a backlog of old ones; and to a protocol 4 Mac the script text goes only
/// when it differs from the text last written. A command is never written ahead of a state
/// offered before it (`beforeCommand`). A new connection starts a new outbox.
public struct StateOutbox: Sendable {
  /// States written and not yet processed: more than one only after a command sent the waiting one early.
  private var inFlight = 0
  private var waiting: PadRemote.State?
  private var lastText: String?
  public init() {}

  /// The state to write now, or nil while a write is under way: it then waits, replacing an older one.
  public mutating func offer(_ state: PadRemote.State, peerVersion: Int) -> PadRemote.State? {
    guard inFlight == 0 else { waiting = state; return nil }
    return start(state, peerVersion: peerVersion)
  }

  /// Call before writing a command: the waiting state, to write first, so the Mac acts on the
  /// command against the state the iPad had when it sent it (a Mac microphone after a script change).
  public mutating func beforeCommand(peerVersion: Int) -> PadRemote.State? {
    guard let next = waiting else { return nil }
    waiting = nil
    return start(next, peerVersion: peerVersion)
  }

  /// A state write finished (or failed); the waiting state to write next, if any.
  public mutating func written(peerVersion: Int) -> PadRemote.State? {
    inFlight = max(0, inFlight - 1)
    guard inFlight == 0, let next = waiting else { return nil }
    waiting = nil
    return start(next, peerVersion: peerVersion)
  }

  private mutating func start(_ state: PadRemote.State, peerVersion: Int) -> PadRemote.State {
    inFlight += 1
    var state = state
    if peerVersion >= 4, state.markdown != nil, state.markdown == lastText { state.markdown = nil }
    else { lastText = state.markdown }
    return state
  }
}

/// Observe this at the meter view, independently of the surrounding remote controls.
@MainActor public final class RemoteMicMeter: ObservableObject {
  @Published public private(set) var levelDB: Double = -60
  public init() {}
  public func show(_ level: Double) {
    let next = level.isFinite ? min(0, max(-60, level)) : -60
    if next != levelDB { levelDB = next }
  }
}
