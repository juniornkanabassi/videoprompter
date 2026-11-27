import AppKit
import PrompterCore
import XCTest
@testable import VideoPrompter

/// Blank lines are the script's paragraph breaks. Return on an empty line adds one, Backspace on an
/// empty line removes one, and the saved Markdown differs from the file by exactly that line break.
final class EditorBlankLineTests: XCTestCase {
  private let scripts = [
    "One.\n\nTwo.\n\nThree.",
    "One.\n\n\nTwo.",
    "\n\nOne.\n\nTwo.\n\n",
    "# Title\n\nOne **bold** line.\n\n## Part\n\nA [link](https://x.y) here.\n",
    "- first\n- second\n\nAfter the list.\n\n1. one\n2. two\n\nEnd.",
    "Before.\n\n> [!info] Graphic\n> On screen.\n\nAfter.",
    "Line one\nline two\n\n*Italic* paragraph.\n\n[pause]\n\nLast.",
    "Code next.\n\n```\nlet x = 1\n```\n\nAfter code.",
    "Français, déjà vu — « oui ».\n\nEmoji 👋🏽 line.\n\nEnd.",
    "Intro.\n\n- bullet\n\nPara.\n\n# Heading\n\nPara.\n\n> quoted\n\n3. third"
  ]

  /// Every empty line in the editor, as a visible index where the caret sits on it.
  private func blankLines(_ text: String) -> [Int] {
    let units = Array(text.utf16)
    return units.indices.filter { units[$0] == 10 && ($0 == 0 || units[$0 - 1] == 10) }
  }

  private func inserting(_ string: String, at offset: Int, in markdown: String) -> String {
    let copy = NSMutableString(string: markdown)
    copy.insert(string, at: offset)
    return copy as String
  }

  func testReturnOnEveryEmptyLineAddsExactlyOneLineBreakToTheFile() throws {
    for script in scripts {
      let model = FormattedMarkdownEditModel(markdown: script)
      let shown = model.rendered().string
      for index in blankLines(shown) {
        let next = try XCTUnwrap(model.replacing(NSRange(location: index, length: 0), with: "\n"),
          "Return refused on empty line at \(index) of \(script.debugDescription)")
        XCTAssertEqual(next.rendered().string, inserting("\n", at: index, in: shown))
        let offset = try XCTUnwrap(model.sourceOffset(forVisibleIndex: index))
        XCTAssertEqual(next.markdown, inserting("\n", at: offset, in: script), script.debugDescription)
      }
    }
  }

  func testBackspaceOnEveryEmptyLineRemovesExactlyThatLineBreakFromTheFile() throws {
    for script in scripts {
      let model = FormattedMarkdownEditModel(markdown: script)
      let shown = model.rendered().string as NSString
      for index in blankLines(shown as String) where index > 0 && !isAboveFence(index, in: model, script) {
        // Backspace with the caret on the empty line deletes the line break before it.
        let next = try XCTUnwrap(model.replacing(NSRange(location: index - 1, length: 1), with: ""),
          "Backspace refused on empty line at \(index) of \(script.debugDescription)")
        XCTAssertEqual(next.rendered().string, shown.replacingCharacters(in: NSRange(location: index - 1, length: 1), with: ""))
        let offset = try XCTUnwrap(model.sourceOffset(forVisibleIndex: index - 1))
        XCTAssertEqual((script as NSString).character(at: offset), 10)
        XCTAssertEqual(next.markdown, (script as NSString).replacingCharacters(in: NSRange(location: offset, length: 1), with: ""),
          script.debugDescription)
      }
    }
  }

  /// Next to a code fence a joined line break would change what is code, so Backspace on that blank
  /// line is refused (the editor says so and nothing changes) instead of rewriting the fence.
  private func isAboveFence(_ index: Int, in model: FormattedMarkdownEditModel, _ script: String) -> Bool {
    guard let offset = model.sourceOffset(forVisibleIndex: index - 1) else { return false }
    let source = script as NSString
    let after = source.substring(from: offset + 1).trimmingCharacters(in: .newlines)
    let before = source.substring(to: offset).trimmingCharacters(in: .newlines)
    return after.hasPrefix("```") || before.hasSuffix("```")
  }

  func testBackspaceBesideACodeFenceIsRefusedWithoutChangingTheFile() throws {
    let script = "Code next.\n\n```\nlet x = 1\n```\n\nAfter code."
    let model = FormattedMarkdownEditModel(markdown: script)
    let shown = model.rendered().string as NSString
    let above = shown.range(of: "\n\nlet").location
    let below = shown.range(of: "\n\nAfter").location
    XCTAssertNil(model.replacing(NSRange(location: above, length: 1), with: ""))
    XCTAssertNil(model.replacing(NSRange(location: below, length: 1), with: ""))
    XCTAssertEqual(model.markdown, script)
  }

  /// The mockup's three cases: one blank line, Backspace takes it away, Return twice gives two.
  func testAddingAndRemovingBlankLinesRoundTripsToTheSameBytes() throws {
    let script = "# Title\n\nWhat would stop PSG?\n\nA short while ago.\n\nAnd it seems.\n"
    var model = FormattedMarkdownEditModel(markdown: script)
    let gap = (model.rendered().string as NSString).range(of: "?\n\n").location + 2
    model = try XCTUnwrap(model.replacing(NSRange(location: gap, length: 0), with: "\n"))
    XCTAssertEqual(model.markdown, script.replacingOccurrences(of: "PSG?\n\n", with: "PSG?\n\n\n"))
    model = try XCTUnwrap(model.replacing(NSRange(location: gap, length: 1), with: ""))
    XCTAssertEqual(model.markdown, script)
    model = try XCTUnwrap(model.replacing(NSRange(location: gap - 1, length: 1), with: ""))
    XCTAssertEqual(model.markdown, script.replacingOccurrences(of: "PSG?\n\n", with: "PSG?\n"))
    model = try XCTUnwrap(model.replacing(NSRange(location: gap - 1, length: 0), with: "\n"))
    XCTAssertEqual(Data(model.markdown.utf8), Data(script.utf8))
  }

  /// The library editor now uses the presenter's spacing: a blank line must still be a real,
  /// selectable line, and its paragraph spacing must not be doubled on top of the text's.
  func testLibraryTypographyDrawsBlankLinesAsParagraphGaps() {
    let settings = PrompterSettings()
    let typography = EditorTypography.library(settings: settings, fontSize: 22)
    XCTAssertEqual(typography.lineSpacing, 22 * settings.lineSpacing, accuracy: 0.001)
    XCTAssertEqual(typography.paragraphSpacing, 22 * settings.paragraphSpacing, accuracy: 0.001)
    let rendered = FormattedMarkdownEditModel(markdown: "One.\n\nTwo.").rendered(fontName: "Lexend Deca", fontSize: 22, typography: typography)
    let text = (rendered.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.paragraphSpacing ?? 0
    XCTAssertEqual(text, typography.paragraphSpacing, accuracy: 0.001)
    let blank = (rendered.attribute(.paragraphStyle, at: 5, effectiveRange: nil) as? NSParagraphStyle)?.paragraphSpacing ?? -1
    XCTAssertEqual(blank, 0)
  }

  /// Editing over the camera draws the reading view's halo; editing without it draws none.
  func testHaloFollowsTheCamera() {
    let model = FormattedMarkdownEditModel(markdown: "Over the picture.")
    let over = model.rendered(typography: EditorTypography(textColor: .white, shadow: EditorTypography.readingHalo))
    XCTAssertTrue(over.attribute(.shadow, at: 0, effectiveRange: nil) as? NSShadow === EditorTypography.readingHalo)
    XCTAssertNil(model.rendered(typography: EditorTypography(textColor: .white)).attribute(.shadow, at: 0, effectiveRange: nil))
    // Reduce Transparency still makes the backdrop opaque; otherwise editing keeps the reading darkness.
    XCTAssertEqual(PresenterView.backdropOpacity(saved: 0.5, reduceTransparency: true), 1)
    XCTAssertEqual(PresenterView.backdropOpacity(saved: 0.5, reduceTransparency: false), 0.5)
    // Behind editable text the picture is at least 55% dark: an undimmed bright frame gets the most,
    // the default dimming almost none, and a stage already that dark none at all.
    func darkness(_ backdrop: Double) -> Double { 1 - (1 - backdrop) * (1 - PresenterEditingSurface.textScrim(backdrop: backdrop)) }
    XCTAssertEqual(PresenterEditingSurface.textScrim(backdrop: 0), 0.55, accuracy: 0.001)
    for backdrop in [0, 0.2, 0.5] { XCTAssertEqual(darkness(backdrop), 0.55, accuracy: 0.001) }
    XCTAssertLessThan(PresenterEditingSurface.textScrim(backdrop: 0.5), 0.11)
    XCTAssertEqual(PresenterEditingSurface.textScrim(backdrop: 0.7), 0)
    XCTAssertEqual(PresenterEditingSurface.textScrim(backdrop: 1), 0)
  }

  /// The editor font follows the presenter's unless the person chose one. The old fixed default,
  /// Lexend Deca, becomes "follow"; any other saved choice stays an override.
  func testEditorFontFollowsThePresenterUnlessOverridden() throws {
    func decoded(_ json: String) throws -> EditorTypographyPreferences {
      try JSONDecoder().decode(EditorTypographyPreferences.self, from: Data(json.utf8))
    }
    XCTAssertEqual(try decoded("{}").previewFontName, "")
    XCTAssertEqual(try decoded(#"{"previewFontName":"Lexend Deca"}"#).previewFontName, "")
    XCTAssertEqual(try decoded(#"{"previewFontName":"Georgia"}"#).previewFontName, "Georgia")
    XCTAssertNil(try decoded("{}").editorColumnEms)
    XCTAssertEqual(try decoded(#"{"editorColumnEms":30}"#).editorColumnEms, 30)
    XCTAssertEqual(try decoded(#"{"editorColumnEms":1}"#).editorColumnEms, EditorColumn.minimumEms)
    let saved = try JSONEncoder().encode(EditorTypographyPreferences(previewFontName: "Georgia", editorColumnEms: 34))
    XCTAssertEqual(try JSONDecoder().decode(EditorTypographyPreferences.self, from: saved).editorColumnEms, 34)
    // A Lexend Deca chosen after the migration survives a restart.
    let chosen = try JSONEncoder().encode(EditorTypographyPreferences(previewFontName: "Lexend Deca"))
    XCTAssertEqual(try JSONDecoder().decode(EditorTypographyPreferences.self, from: chosen).previewFontName, "Lexend Deca")
  }

  /// The column is kept in ems, so the same number of characters fits at any text size.
  func testColumnReadoutCountsCharactersAtAnyTextSize() {
    let small = EditorColumn.charactersPerLine(width: 30 * 18, fontName: "Lexend Deca", fontSize: 18)
    let large = EditorColumn.charactersPerLine(width: 30 * 36, fontName: "Lexend Deca", fontSize: 36)
    // Within a few characters: the text container's fixed edge padding weighs more at a small size.
    XCTAssertEqual(Double(small), Double(large), accuracy: 6)
    // About two characters an em in ordinary prose.
    XCTAssertTrue((45...80).contains(small), "\(small)")
  }

  func testSelectAllDeleteWithAnEmptyCodeBlockLeavesAnEmptyFileThatTakesTyping() throws {
    for script in ["```\n```", "```\n\n```", "Intro.\n\n```\n```\n", "```\n```\n\nAfter.", "Intro.\n```\n\n```", "```\n```\n"] {
      let model = FormattedMarkdownEditModel(markdown: script)
      let length = (model.rendered().string as NSString).length
      guard length > 0 else { XCTAssertTrue(script.hasPrefix("```\n") && script.hasSuffix("```")); continue }
      let empty = try XCTUnwrap(model.replacing(NSRange(location: 0, length: length), with: ""), script.debugDescription)
      XCTAssertEqual(empty.markdown, "", script.debugDescription)
      let typed = try XCTUnwrap(empty.replacing(NSRange(location: 0, length: 0), with: "Hello"))
      XCTAssertEqual(typed.markdown, "Hello")
    }
  }

  func testTypingOverTheBlankLineBelowACodeBlockKeepsItsClosingFence() throws {
    let script = "Code next.\n\n```\nlet x = 1\n```\n\nAfter code."
    let model = FormattedMarkdownEditModel(markdown: script)
    let shown = model.rendered().string as NSString
    let after = shown.range(of: "After code.").location
    // Select the blank line's break under the code block and type over it.
    if let next = model.replacing(NSRange(location: after - 1, length: 1), with: "x") {
      XCTAssertTrue(next.markdown.contains("let x = 1\n```"), next.markdown.debugDescription)
      XCTAssertTrue(next.markdown.hasSuffix("After code."), next.markdown.debugDescription)
    }
    for index in 0..<shown.length {
      for length in 1...min(3, shown.length - index) {
        guard let next = model.replacing(NSRange(location: index, length: length), with: "x") else { continue }
        XCTAssertEqual(next.markdown.components(separatedBy: "```").count, 3,
          "fence lost replacing \(index)+\(length): \(next.markdown.debugDescription)")
      }
    }
  }

  /// An edit from the paragraph into a tilde code block once crashed with NSRangeException.
  func testEditIntoATildeCodeBlockNeverCrashesOrDropsAFence() throws {
    let script = "A.\n\n~~~\ncode\n~~~\n\nB."
    let model = FormattedMarkdownEditModel(markdown: script)
    let shown = model.rendered().string as NSString
    let code = shown.range(of: "code").location
    if let next = model.replacing(NSRange(location: 0, length: code + 1), with: "x") {
      XCTAssertEqual(next.markdown.components(separatedBy: "~~~").count, 3, next.markdown.debugDescription)
    }
    for index in 0..<shown.length {
      for length in 0...(shown.length - index) {
        guard let next = model.replacing(NSRange(location: index, length: length), with: "x") else { continue }
        let fences = next.markdown.components(separatedBy: "~~~").count
        XCTAssertTrue(fences == 3 || fences == 1, "fence split replacing \(index)+\(length): \(next.markdown.debugDescription)")
      }
    }
  }

  func testWindowsLineEndingsKeepTheirParagraphsAndBytes() throws {
    let unix = "# Title\n\nOne line\nand its second.\n\nTwo."
    let windows = unix.replacingOccurrences(of: "\n", with: "\r\n")
    let model = FormattedMarkdownEditModel(markdown: windows)
    XCTAssertEqual(model.rendered().string, FormattedMarkdownEditModel(markdown: unix).rendered().string)
    XCTAssertEqual(PrompterDocument(markdown: windows).blocks.count, 3)
    let shown = model.rendered().string as NSString
    let two = shown.range(of: "Two.").location
    let next = try XCTUnwrap(model.replacing(NSRange(location: two, length: 0), with: "And "))
    XCTAssertEqual(next.markdown, windows.replacingOccurrences(of: "Two.", with: "And Two."))
    // Typing at a line's end goes before its "\r\n"; Return writes "\r\n"; Backspace on a blank line takes a whole one.
    let second = shown.range(of: "second.").location + 7
    XCTAssertEqual(try XCTUnwrap(model.replacing(NSRange(location: second, length: 0), with: "!")).markdown,
      windows.replacingOccurrences(of: "second.", with: "second.!"))
    XCTAssertEqual(try XCTUnwrap(model.replacing(NSRange(location: second, length: 0), with: "\n")).markdown,
      windows.replacingOccurrences(of: "second.", with: "second.\r\n"))
    XCTAssertEqual(try XCTUnwrap(model.replacing(NSRange(location: two - 1, length: 1), with: "")).markdown,
      windows.replacingOccurrences(of: "second.\r\n\r\n", with: "second.\r\n"))
  }

  /// The grips are big enough to hit, no taller than that, and never over the scroll bar.
  func testColumnGripsAreBoundedAndClearOfTheScrollBar() {
    XCTAssertGreaterThanOrEqual(LibraryScriptEditor.gripSize.width, 20)
    XCTAssertGreaterThanOrEqual(LibraryScriptEditor.gripSize.height, 44)
    XCTAssertLessThan(LibraryScriptEditor.gripSize.height, 100)
    let padding: CGFloat = 24, full: CGFloat = 900, lane: CGFloat = 15, half = LibraryScriptEditor.gripSize.width / 2
    for width in stride(from: CGFloat(300), through: full, by: 2) {
      let places = LibraryScriptEditor.gripCentres(padding: padding, full: full, width: width, scrollerLane: lane)
      let trailing = (places.trailing - half)...(places.trailing + half)
      XCTAssertFalse(trailing.overlaps((padding + full - lane + 0.5)...(padding + full - 0.5)), "\(width)")
      // Outside the column's own edges, so an idle grip never sits on a letter.
      XCTAssertLessThanOrEqual(places.leading + half, padding + (full - width) / 2)
      XCTAssertGreaterThanOrEqual(places.trailing - half, padding + (full + width) / 2)
    }
  }
}
