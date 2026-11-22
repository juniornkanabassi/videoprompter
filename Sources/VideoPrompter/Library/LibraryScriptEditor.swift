import AppKit
import SwiftUI

/// The library editor's text column: the full pane by default, or a width the person drags. It is kept
/// in ems of the editor's text size, so the same number of characters fit on a line at any size.
enum EditorColumn {
  /// About 25 characters of ordinary prose in most fonts.
  static let minimumEms = 12.0
  static let maximumEms = 200.0
  static func repair(_ ems: Double) -> Double { ems.isFinite ? min(max(ems, minimumEms), maximumEms) : maximumEms }

  /// Average advance of ordinary prose in this font, so the readout counts real characters, spaces included.
  static func averageCharacterWidth(fontName: String, fontSize: Double) -> CGFloat {
    let sample = "The quick brown fox jumps over the lazy dog, then reads the whole script aloud once more. " as NSString
    let font = FormattedMarkdownEditModel.font(name: fontName, size: fontSize)
    return sample.size(withAttributes: [.font: font]).width / CGFloat(sample.length)
  }

  /// Characters per line in a column `width` points wide, less the text container's own edge padding.
  static func charactersPerLine(width: CGFloat, fontName: String, fontSize: Double) -> Int {
    let usable = max(0, width - 2 * NSTextContainer().lineFragmentPadding)
    return Int((usable / max(0.1, averageCharacterWidth(fontName: fontName, fontSize: fontSize))).rounded())
  }
}

/// The library's script editor: the presenter's type at the editor's size, in a column with a drag
/// handle on each edge. Dragging narrows or widens the text live with a characters-per-line readout;
/// a double-click fills the pane again; the width is remembered.
struct LibraryScriptEditor: View {
  @ObservedObject var store: AppStore
  @Binding var markdown: String
  let padding: CGFloat
  var onUnsupportedEdit: () -> Void
  /// While a handle is dragged: the column's width when the drag began and its live width.
  @State private var drag: (start: CGFloat, width: CGFloat)?
  @State private var hovered = false
  private static let handleWidth = Space.md
  /// Each key press on a handle (VoiceOver, Full Keyboard Access) moves the column this many ems.
  private static let step = 2.0

  var body: some View {
    GeometryReader { geometry in
      let full = max(1, geometry.size.width - 2 * padding)
      let fontSize = store.previewFontSize
      let saved = store.editorColumnEms.map { CGFloat($0 * fontSize) }
      let width = min(full, drag?.width ?? saved ?? full)
      let inset = (full - width) / 2
      let characters = EditorColumn.charactersPerLine(width: width, fontName: store.editorFontName, fontSize: fontSize)
      FormattedMarkdownEditor(markdown: $markdown, fontName: store.editorFontName, fontSize: fontSize,
        onUnsupportedEdit: onUnsupportedEdit,
        typography: EditorTypography.library(settings: store.settings, fontSize: fontSize, horizontalInset: inset))
        .help("Type or paste your script; changes save automatically")
        .padding(padding)
        .overlay(alignment: .topLeading) {
          ZStack(alignment: .topLeading) {
            handle(leading: true, width: width, full: full, characters: characters)
              .position(x: padding + inset - Self.handleWidth / 2, y: geometry.size.height / 2)
            handle(leading: false, width: width, full: full, characters: characters)
              .position(x: padding + inset + width + Self.handleWidth / 2, y: geometry.size.height / 2)
            if drag != nil {
              Text("\(characters) characters per line")
                .font(UIType.secondary.monospacedDigit()).padding(.horizontal, Space.sm).padding(.vertical, Space.xs)
                .background(.regularMaterial, in: Capsule()) // grid: ok a short live readout stays on one line while dragging
                .fixedSize()
                .position(x: padding + full / 2, y: padding + Space.lg)
                .accessibilityHidden(true)
            }
          }.frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
    }
  }

  private func handle(leading: Bool, width: CGFloat, full: CGFloat, characters: Int) -> some View {
    let fontSize = store.previewFontSize
    let narrowest = min(full, CGFloat(EditorColumn.minimumEms * fontSize))
    let active = hovered || drag != nil
    return Capsule().fill(Color.secondary.opacity(active ? 0.8 : 0.3))
      .frame(width: Space.xs, height: Space.section + Space.sm)
      .frame(width: Self.handleWidth).frame(maxHeight: .infinity)
      .contentShape(Rectangle())
      .pointerStyle(.columnResize)
      .onHover { hovered = $0 }
      .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
        .onChanged { value in
          let start = drag?.start ?? width
          // Both edges move together, so the column stays centred under the pointer's edge.
          let change = 2 * (leading ? -value.translation.width : value.translation.width)
          drag = (start, min(full, max(narrowest, start + change)))
        }
        .onEnded { _ in
          if let drag { save(width: drag.width, full: full) }
          drag = nil
        })
      .simultaneousGesture(TapGesture(count: 2).onEnded { store.editorColumnEms = nil })
      .help("Drag to narrow or widen the text. Double-click to fill the pane.")
      .accessibilityElement()
      .accessibilityLabel("Text column width")
      .accessibilityValue(width >= full - 1 ? "Full width, \(characters) characters per line" : "\(characters) characters per line")
      .accessibilityAdjustableAction { direction in
        let ems = Double(width) / fontSize
        switch direction {
        case .increment: save(width: CGFloat((ems + Self.step) * fontSize), full: full)
        case .decrement: save(width: max(narrowest, CGFloat((ems - Self.step) * fontSize)), full: full)
        @unknown default: break
        }
      }
      .accessibilityAction(named: "Fill the pane") { store.editorColumnEms = nil }
  }

  /// A column dragged out to the pane's edges is "full width", so it follows the pane as it resizes.
  private func save(width: CGFloat, full: CGFloat) {
    store.editorColumnEms = width >= full - 1 ? nil : EditorColumn.repair(Double(width) / store.previewFontSize)
  }
}
