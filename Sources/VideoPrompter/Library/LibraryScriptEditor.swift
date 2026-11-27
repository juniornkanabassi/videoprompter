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
/// grip beside each edge. Dragging narrows or widens the text live with a characters-per-line readout;
/// a double-click on a grip fills the pane again; the width is remembered. With Full Keyboard Access a
/// grip takes focus: the arrow keys step the width and Return fills the pane. The editor text popover
/// has the same choice as a menu.
struct LibraryScriptEditor: View {
  @ObservedObject var store: AppStore
  @Binding var markdown: String
  let padding: CGFloat
  var onUnsupportedEdit: () -> Void
  /// While a grip is dragged: the column's width when the drag began and its live width.
  @State private var drag: (start: CGFloat, width: CGFloat)?
  @State private var hovered = false
  @FocusState private var focusedGrip: Bool?
  /// At least 20 by 44 points to hit, and only that tall, so the text margin beside it still takes clicks.
  static let gripSize = CGSize(width: Space.xl, height: 2 * Space.section)
  /// Each key press on a grip (VoiceOver, Full Keyboard Access) moves the column this many ems.
  private static let step = 2.0

  /// Side margin wide enough for a grip and its gap outside the column on both sides, also in the
  /// compact layout, so neither grip leaves the pane and the trailing one clears the scroll bar.
  static func gutter(padding: CGFloat) -> CGFloat { max(padding, gripSize.width + Space.xs) }

  var body: some View {
    let gutter = Self.gutter(padding: padding)
    GeometryReader { geometry in
      let full = max(1, geometry.size.width - 2 * gutter)
      let fontSize = store.previewFontSize
      let saved = store.editorColumnEms.map { CGFloat($0 * fontSize) }
      let width = min(full, drag?.width ?? saved ?? full)
      let inset = (full - width) / 2
      let characters = EditorColumn.charactersPerLine(width: width, fontName: store.editorFontName, fontSize: fontSize)
      let places = Self.gripCentres(padding: gutter, full: full, width: width)
      FormattedMarkdownEditor(markdown: $markdown, fontName: store.editorFontName, fontSize: fontSize,
        onUnsupportedEdit: onUnsupportedEdit,
        typography: EditorTypography.library(settings: store.settings, fontSize: fontSize, horizontalInset: inset))
        .help("Type or paste your script; changes save automatically")
        .padding(.horizontal, gutter).padding(.vertical, padding)
        .overlay(alignment: .topLeading) {
          ZStack(alignment: .topLeading) {
            grip(leading: true, width: width, full: full, characters: characters)
              .position(x: places.leading, y: geometry.size.height / 2)
            grip(leading: false, width: width, full: full, characters: characters)
              .position(x: places.trailing, y: geometry.size.height / 2)
            if drag != nil {
              Text("\(characters) characters per line")
                .font(UIType.secondary.monospacedDigit()).padding(.horizontal, Space.sm).padding(.vertical, Space.xs)
                .background(.regularMaterial, in: Capsule()) // grid: ok a short live readout stays on one line while dragging
                .fixedSize()
                .position(x: gutter + full / 2, y: padding + Space.lg)
                .accessibilityHidden(true)
            }
          }.frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
    }
  }

  /// Each grip sits a little outside its column edge, so an idle one is not mistaken for the caret.
  /// The trailing one never covers the text view's scroll bar: next to it, it moves out past the edge.
  static func gripCentres(padding: CGFloat, full: CGFloat, width: CGFloat,
    scrollerLane: CGFloat = max(15, NSScroller.scrollerWidth(for: .regular, scrollerStyle: NSScroller.preferredScrollerStyle)))
    -> (leading: CGFloat, trailing: CGFloat)
  {
    let inset = (full - width) / 2
    let half = gripSize.width / 2
    let leading = padding + inset - Space.xs - half
    var trailing = padding + inset + width + Space.xs + half
    let textEnd = padding + full
    if trailing - half < textEnd, trailing + half > textEnd - scrollerLane { trailing = textEnd + half }
    return (leading, trailing)
  }

  private func grip(leading: Bool, width: CGFloat, full: CGFloat, characters: Int) -> some View {
    let fontSize = store.previewFontSize
    let narrowest = min(full, CGFloat(EditorColumn.minimumEms * fontSize))
    let active = hovered || drag != nil || focusedGrip == leading
    // Widening is outward: left for the leading grip, right for the trailing one.
    func widen(_ ems: Double) {
      let next = CGFloat((Double(width) / fontSize + ems) * fontSize)
      save(width: min(full, max(narrowest, next)), full: full)
    }
    return Capsule().fill(Color.secondary.opacity(active ? 0.8 : 0.15))
      .frame(width: Space.xs, height: Space.section)
      .frame(width: Self.gripSize.width, height: Self.gripSize.height)
      .contentShape(Rectangle())
      .pointerStyle(.columnResize)
      .onHover { hovered = $0 }
      .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
        .onChanged { value in
          let start = drag?.start ?? width
          // Global points are zoomed with the window's interface size; the column is laid out before it.
          let moved = value.translation.width / store.uiZoom
          // Both edges move together, so the column stays centred under the pointer's edge.
          let change = 2 * (leading ? -moved : moved)
          drag = (start, min(full, max(narrowest, start + change)))
        }
        .onEnded { _ in
          if let drag { save(width: drag.width, full: full) }
          drag = nil
        })
      .simultaneousGesture(TapGesture(count: 2).onEnded { store.editorColumnEms = nil })
      .focusable()
      .focused($focusedGrip, equals: leading)
      .onKeyPress(.leftArrow) { widen(leading ? Self.step : -Self.step); return .handled }
      .onKeyPress(.rightArrow) { widen(leading ? -Self.step : Self.step); return .handled }
      .onKeyPress(.return) { store.editorColumnEms = nil; return .handled }
      .help("Drag to narrow or widen the text. Double-click to fill the pane.")
      .accessibilityElement()
      .accessibilityLabel("Text column width")
      .accessibilityValue(width >= full - 1 ? "Full width, \(characters) characters per line" : "\(characters) characters per line")
      .accessibilityAdjustableAction { direction in
        switch direction {
        case .increment: widen(Self.step)
        case .decrement: widen(-Self.step)
        @unknown default: break
        }
      }
      .accessibilityAction(named: "Fill the pane") { store.editorColumnEms = nil }
      // One control is enough for VoiceOver: the leading grip mirrors the trailing one.
      .accessibilityHidden(leading)
  }

  /// A column dragged out to the pane's edges is "full width", so it follows the pane as it resizes.
  private func save(width: CGFloat, full: CGFloat) {
    store.editorColumnEms = width >= full - 1 ? nil : EditorColumn.repair(Double(width) / store.previewFontSize)
  }
}

/// The editor text popover's column choice, for anyone not dragging: fill the pane or a set width.
struct EditorColumnChoice: View {
  @ObservedObject var store: AppStore
  static let presetEms: [Double] = [26, 32, 38, 44]
  var body: some View {
    let current = store.editorColumnEms
    let values: [Double?] = [nil] + Self.presetEms + (current.map { Self.presetEms.contains($0) ? [] : [$0] } ?? [])
    let names = values.map { ems in
      ems.map { "\(EditorColumn.charactersPerLine(width: CGFloat($0 * store.previewFontSize), fontName: store.editorFontName, fontSize: store.previewFontSize)) characters" }
        ?? "Fill the pane"
    }
    ReadingChoice(title: "Text column", values: values, names: names, selection: $store.editorColumnEms, zoom: store.uiZoom)
  }
}
