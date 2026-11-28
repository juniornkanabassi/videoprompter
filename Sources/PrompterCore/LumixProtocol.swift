import Foundation

/// Panasonic LUMIX vendor PTP over USB (camera in USB mode "PC (Tether)").
/// Codes from libgphoto2's `ptp.h` and checked on a DC-S1M2ES, firmware 1.3, on 22 Nov 2026.
public enum LumixPTP {
  public static let usbVendorID = 0x04DA
  // Operation codes.
  public static let getProperty: UInt16 = 0x9402
  public static let setProperty: UInt16 = 0x9403
  public static let listProperty: UInt16 = 0x9108
  public static let pollStatus: UInt16 = 0x9414
  public static let movieRecControl: UInt16 = 0x940C
  public static let recordStart: UInt32 = 0x0700_0011
  public static let recordStop: UInt32 = 0x0700_0012
  /// The camera's "device property changed" event; its parameter names the group that changed.
  public static let propertyChangedEvent: UInt16 = 0xC102
  public static let statusChangedEvent: UInt16 = 0xC107

  /// 0x12000013 through `pollStatus`: 0 standby, 1 recording, others are busy states.
  public static let recordingState: UInt32 = 0x1200_0013
  /// 0x12000010 group: 0x12000012 is the movie time left on the card, in seconds.
  public static let mediaGroup: UInt32 = 0x1200_0010
  public static let movieSecondsLeft: UInt32 = 0x1200_0012

  public enum Setting: String, CaseIterable, Sendable {
    case iso, shutter, aperture, kelvin
    /// The property read and written for the value.
    public var code: UInt32 {
      switch self {
      case .iso: 0x0200_0021
      case .shutter: 0x0200_0031
      case .aperture: 0x0200_0041
      case .kelvin: 0x0200_0052
      }
    }
    /// The group `getProperty` is asked for; the reply lists every property in it.
    public var group: UInt32 { code & 0xFFFF_FFF0 }
    public var valueSize: Int { self == .iso || self == .shutter ? 4 : 2 }
    public var title: String {
      switch self {
      case .iso: "ISO"
      case .shutter: "Shutter"
      case .aperture: "Iris"
      case .kelvin: "White balance"
      }
    }
  }

  /// A command container (type 1) with up to five parameters.
  public static func command(_ code: UInt16, _ params: [UInt32] = [], transaction: UInt32) -> Data {
    var data = Data()
    data.appendLE(UInt32(12 + 4 * params.count)); data.appendLE(UInt16(1)); data.appendLE(code); data.appendLE(transaction)
    for param in params { data.appendLE(param) }
    return data
  }

  /// The data phase of `setProperty`: code, value size, value (little-endian).
  public static func setPayload(_ setting: Setting, value: UInt32) -> Data {
    var data = Data()
    data.appendLE(setting.code); data.appendLE(UInt32(setting.valueSize))
    if setting.valueSize == 2 { data.appendLE(UInt16(truncatingIfNeeded: value)) } else { data.appendLE(value) }
    return data
  }

  /// Every (code, value) in a `getProperty` or `pollStatus` reply: repeated code(4), size(4), value(size).
  /// Values of 2 or 4 bytes are read; other sizes are skipped.
  public static func properties(_ data: Data) -> [UInt32: UInt32] {
    var result: [UInt32: UInt32] = [:]
    var offset = 0
    let bytes = [UInt8](data)
    while offset + 8 <= bytes.count {
      let code = bytes.le32(offset), size = Int(bytes.le32(offset + 4))
      guard size >= 0, offset + 8 + size <= bytes.count else { break }
      if size == 4 { result[code] = bytes.le32(offset + 8) } else if size == 2 { result[code] = UInt32(bytes.le16(offset + 8)) }
      offset += 8 + size
    }
    return result
  }

  /// The allowed values from a `listProperty` reply, laid out as libgphoto2 reads it:
  /// header length (in 32-bit words) at byte 4, the current value at `header * 4 + 8`, then a 32-bit count and the list.
  public static func allowedValues(_ data: Data, valueSize: Int) -> (current: UInt32, values: [UInt32])? {
    let bytes = [UInt8](data)
    guard bytes.count >= 8, valueSize == 2 || valueSize == 4 else { return nil }
    let start = Int(bytes.le32(4)) * 4 + 8
    let read = { (at: Int) -> UInt32 in valueSize == 2 ? UInt32(bytes.le16(at)) : bytes.le32(at) }
    guard start + valueSize + 4 <= bytes.count else { return nil }
    let current = read(start)
    let count = Int(bytes.le32(start + valueSize))
    let first = start + valueSize + 4
    guard count >= 0, count < 1000, first + count * valueSize <= bytes.count else { return nil }
    return (current, (0..<count).map { read(first + $0 * valueSize) })
  }

  /// How the camera's raw value reads to a person.
  public static func label(_ setting: Setting, _ raw: UInt32) -> String {
    switch setting {
    case .iso: return raw == 0xFFFF_FFFF ? "Auto" : "\(raw)"
    case .aperture: return raw == 0xFFFF ? "–" : String(format: raw % 10 == 0 ? "f/%.0f" : "f/%.1f", Double(raw) / 10)
    case .kelvin: return "\(raw)K"
    case .shutter:
      if raw == 0xFFFF_FFFF { return "B" } // Bulb in libgphoto2
      // The top bit marks a whole exposure in thousandths of a second (1"); otherwise it is 1/(value ÷ 1000).
      if raw & 0x8000_0000 != 0 {
        let seconds = Double(raw & 0x7FFF_FFFF) / 1000
        return seconds == seconds.rounded() ? "\(Int(seconds))\"" : String(format: "%.1f\"", seconds)
      }
      let denominator = Double(raw) / 1000
      return denominator == denominator.rounded() ? "1/\(Int(denominator))" : String(format: "1/%.1f", denominator)
    }
  }

  /// The camera's response code is in bytes 6...7 of the response container.
  public static func responseCode(_ response: Data?) -> UInt16? {
    guard let response, response.count >= 8 else { return nil }
    return [UInt8](response).le16(6)
  }
  /// An event container's code (bytes 6...7), for example 0xC102 when a setting or its allowed values change.
  public static func eventCode(_ event: Data) -> UInt16? { responseCode(event) }
  public static let ok: UInt16 = 0x2001
  public static let deviceBusy: UInt16 = 0x2019
  public static let invalidParameter: UInt16 = 0x201D
}

/// PTP over the network (PTP/IP, CIPA DC-X005) as the S1II speaks it in Tether > Via Network:
/// every packet is length(4) + type(4) + payload, little-endian, on TCP 15740 (inside TLS on this camera).
public enum LumixPTPIP {
  public static let port: UInt16 = 15740
  public enum Kind: UInt32 {
    case initCommandRequest = 1, initCommandAck, initEventRequest, initEventAck, initFail
    case operationRequest, operationResponse, event, startData, data, cancel, endData
  }

  public static func packet(_ kind: Kind, _ payload: Data) -> Data {
    var data = Data(); data.appendLE(UInt32(8 + payload.count)); data.appendLE(kind.rawValue); data.append(payload); return data
  }

  /// Our 16-byte ID, our name (UTF-16, NUL-terminated) and protocol version 1.0.
  public static func initCommand(guid: UUID, name: String) -> Data {
    var payload = withUnsafeBytes(of: guid.uuid) { Data($0) }
    for unit in (name + "\0").utf16 { payload.appendLE(unit) }
    payload.appendLE(UInt32(0x0001_0000))
    return packet(.initCommandRequest, payload)
  }

  public static func initEvent(connection: UInt32) -> Data {
    var payload = Data(); payload.appendLE(connection); return packet(.initEventRequest, payload)
  }

  /// An operation; with `out` it is followed by its data phase (start data, then end data).
  public static func operation(_ code: UInt16, _ params: [UInt32], transaction: UInt32, out: Data? = nil) -> Data {
    var payload = Data(); payload.appendLE(UInt32(out == nil ? 1 : 2)); payload.appendLE(code); payload.appendLE(transaction)
    for param in params { payload.appendLE(param) }
    var data = packet(.operationRequest, payload)
    if let out {
      var start = Data(); start.appendLE(transaction); start.appendLE(UInt64(out.count))
      var end = Data(); end.appendLE(transaction); end.append(out)
      data.append(packet(.startData, start)); data.append(packet(.endData, end))
    }
    return data
  }

  /// Splits whole packets off the front of `buffer`, leaving any partial one in place.
  public static func take(_ buffer: inout Data) -> [(kind: UInt32, payload: Data)] {
    var out: [(UInt32, Data)] = []
    while buffer.count >= 8 {
      let bytes = [UInt8](buffer.prefix(8)), length = Int(bytes.le32(0))
      guard length >= 8 else { buffer.removeAll(); break } // garbage: drop it rather than spin
      guard buffer.count >= length else { break }
      out.append((bytes.le32(4), Data(buffer.dropFirst(8).prefix(length - 8))))
      buffer = Data(buffer.dropFirst(length))
    }
    return out
  }
}

private extension Data {
  mutating func appendLE<T: FixedWidthInteger>(_ value: T) { Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) } }
}
private extension Array where Element == UInt8 {
  func le16(_ at: Int) -> UInt16 { UInt16(self[at]) | UInt16(self[at + 1]) << 8 }
  func le32(_ at: Int) -> UInt32 { UInt32(self[at]) | UInt32(self[at + 1]) << 8 | UInt32(self[at + 2]) << 16 | UInt32(self[at + 3]) << 24 }
}
