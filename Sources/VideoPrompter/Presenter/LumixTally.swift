import SwiftUI
import PrompterCore

/// The prompter's tally: a red frame and REC with the take time while the LUMIX records to its card.
/// It sits inside the mirrored stage, so it reads the right way round through the glass.
struct LumixTallyOverlay: View {
  @ObservedObject var lumix: LumixCamera
  @ObservedObject var hdmi = HDMITimecodeTally.shared
  var zoom: Double = 1
  /// USB knows for certain; HDMI timecode is the fallback when the camera's USB-C port holds an SSD.
  private var since: Date? { lumix.isRecording ? lumix.recordingSince : hdmi.recordingSince }
  var body: some View {
    if lumix.isRecording || hdmi.isRecording {
      ZStack(alignment: .topTrailing) {
        Rectangle().strokeBorder(Color.red, lineWidth: 10 * zoom)
        TimelineView(.periodic(from: .now, by: 1)) { context in
          HStack(spacing: Space.sm * zoom) {
            Circle().fill(.white).frame(width: 12 * zoom, height: 12 * zoom)
            Text("REC " + Self.elapsed(since: since, now: context.date))
              .font(.system(size: 22 * zoom, weight: .bold).monospacedDigit())
          }
          .foregroundStyle(.white)
          .padding(.horizontal, Space.md * zoom).padding(.vertical, Space.sm * zoom)
          .background(Color.red, in: Capsule())
          .padding(Space.xxl * zoom)
        }
      }
      .allowsHitTesting(false)
      .accessibilityElement().accessibilityLabel("Camera recording").accessibilityIdentifier("lumix-tally")
    }
  }
  static func elapsed(since start: Date?, now: Date) -> String {
    let seconds = max(0, Int(now.timeIntervalSince(start ?? now)))
    return seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
      : String(format: "%d:%02d", seconds / 60, seconds % 60)
  }
}

/// Record on the camera, with ISO, shutter, iris and white balance under the arrow. Shown only while a LUMIX is connected.
struct LumixBarControl: View {
  @ObservedObject var lumix: LumixCamera
  var snug = false
  @State private var notice: String?
  var body: some View {
    BarDeviceControl(title: lumix.isRecording ? "Stop" : "Rec", onSymbol: lumix.isRecording ? "stop.fill" : "record.circle", offSymbol: "record.circle",
      isOn: true, snug: snug, isEnabled: !lumix.isSwitching, isToggle: false,
      toggleHelp: lumix.isRecording ? "Stop recording on \(lumix.name ?? "the camera")" : "Record on \(lumix.name ?? "the camera")'s card",
      menuLabel: "Camera settings", menuValue: summary, toggle: toggle) {
      Text(lumix.name ?? "LUMIX")
      ForEach(LumixPTP.Setting.allCases, id: \.self) { setting in
        Menu("\(setting.title) (\(lumix.values[setting].map { LumixPTP.label(setting, $0) } ?? "–"))") {
          ForEach(lumix.choices[setting] ?? [], id: \.self) { raw in
            Button { Task { notice = await lumix.set(setting, to: raw) } } label: {
              if lumix.values[setting] == raw { Label(LumixPTP.label(setting, raw), systemImage: "checkmark") } else { Text(LumixPTP.label(setting, raw)) }
            }
          }
        }.disabled(lumix.isRecording || (lumix.choices[setting] ?? []).isEmpty)
      }
      if let seconds = lumix.movieSecondsLeft { Text("Card: \(seconds / 60) min of video left") }
    }
    .alert("Camera", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) { Button("OK") {} } message: { Text(notice ?? "") }
  }
  private var summary: String {
    LumixPTP.Setting.allCases.compactMap { setting in lumix.values[setting].map { LumixPTP.label(setting, $0) } }.joined(separator: ", ")
  }
  private func toggle() { Task { notice = await lumix.setRecording(!lumix.isRecording) } }
}
