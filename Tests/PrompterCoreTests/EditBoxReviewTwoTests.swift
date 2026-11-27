import AppKit
import PrompterCore
import SwiftUI
import XCTest
@testable import VideoPrompter

/// Round 2 review (Sol, Gemini Neon) of the edit box and library editor: the scrim over a bright
/// backdrop colour, the edit header at 200%, the compact grips, the text popover and Windows line endings.
@MainActor final class EditBoxReviewTwoTests: XCTestCase {
  // MARK: Edit box

  func testScrimCountsAWhiteBackdropOverAWhiteFrame() {
    XCTAssertEqual(PresenterEditingSurface.brightness(hex: "#FFFFFF"), 1, accuracy: 0.001)
    XCTAssertEqual(PresenterEditingSurface.brightness(hex: "#000000"), 0, accuracy: 0.001)
    // Black keeps today's look.
    for backdrop in [0.0, 0.3, 0.5, 0.7, 1] {
      XCTAssertEqual(PresenterEditingSurface.textScrim(backdrop: backdrop, brightness: 0),
        PresenterEditingSurface.textScrim(backdrop: backdrop), accuracy: 0.0001)
    }
    // Any colour, any opacity: the brightest channel behind the words, over a white frame, stays at
    // or under 45%, which keeps white text at about 4.7:1 before its halo.
    for hex in ["#FFFFFF", "#FFD60A", "#3A7BFF", "#808080", "#000000"] {
      let brightness = PresenterEditingSurface.brightness(hex: hex)
      for backdrop in stride(from: 0.0, through: 1, by: 0.1) {
        let behind = brightness * backdrop + (1 - backdrop)
        let shown = (1 - PresenterEditingSurface.textScrim(backdrop: backdrop, brightness: brightness)) * behind
        XCTAssertLessThanOrEqual(shown, 1 - PresenterEditingSurface.minimumDarkness + 0.0001, "\(hex) at \(backdrop)")
      }
    }
    XCTAssertEqual(PresenterEditingSurface.textScrim(backdrop: 0.5, brightness: 1), 0.55, accuracy: 0.001)
  }

  func testEditHeaderKeepsCancelAndSaveWholeAt200PercentIn720By520() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("EditHeader-\(UUID())")
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    let defaults = freshDefaults("EditHeader200")
    let store = flushedAtTeardown(AppStore(arguments: ["test", "--data-directory", root.path], defaults: defaults))
    let record = try await store.createScript(title: "Header", markdown: "Read these words.\n\nAnd these.")
    store.settings.mode = "Manual"
    store.session.present(record: record, settings: store.settings)
    let camera = CameraModel(defaults: defaults), recorder = CameraRecorder(defaults: defaults)
    camera.displayMode = .prompterWithVideo
    let draft = PresenterDraft(record: record)
    draft.begin(session: store.session)
    for zoom in [1.0, 1.5, 2.0] {
      store.uiZoom = zoom
      let view = PresenterView(store: store, session: store.session, draft: draft, camera: camera, startsCamera: false,
        recorder: recorder, shell: PresenterShell(reading: false))
        .environment(\.presenterReduceTransparency, false)
      let (window, host) = await LibraryAX.host(view, size: .init(width: 720, height: 520))
      defer { LibraryAX.close(window) }
      host.sizingOptions = []
      window.setContentSize(.init(width: 720, height: 520))
      host.frame = .init(x: 0, y: 0, width: 720, height: 520)
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(100))
      // The box clips its header band, so each button must sit inside the band.
      let band = try XCTUnwrap(LibraryAX.elements(host).first { LibraryAX.value($0, "accessibilityIdentifier") == "presenter-editing-band" })
      let visible = try XCTUnwrap(band.value(forKey: "accessibilityFrame") as? NSValue).rectValue
      for name in ["Cancel editing", "Save changes"] {
        let button = try XCTUnwrap(LibraryAX.named(name, in: host).first, "\(name) at \(zoom)")
        let frame = try XCTUnwrap(button.value(forKey: "accessibilityFrame") as? NSValue).rectValue
        XCTAssertTrue(visible.insetBy(dx: -0.5, dy: -0.5).contains(frame), "\(name) at \(zoom): \(frame) outside \(visible)")
        XCTAssertGreaterThanOrEqual(frame.width, 50 * zoom, "\(name) at \(zoom) is whole")
      }
    }
  }

  /// In a 720 by 520 window at 200% the box gives its header about 215 points before zoom.
  func testEditHeaderFitsItsNarrowestBox() {
    for width in [CGFloat(180), 215, 260, 320] {
      let band = NSHostingController(rootView: PresenterEditingBand(isSaving: false, compact: true, save: {}, cancel: {}))
      XCTAssertLessThanOrEqual(band.sizeThatFits(in: CGSize(width: width, height: 200)).width, width, "\(width)")
    }
  }

  // MARK: Library editor

  func testCompactGripsStayInsideThePaneAndClearOfTheScrollBar() {
    let half = LibraryScriptEditor.gripSize.width / 2, lane: CGFloat = 15
    for padding in [Space.md, Space.xxl] {
      let gutter = LibraryScriptEditor.gutter(padding: padding)
      XCTAssertGreaterThanOrEqual(gutter, LibraryScriptEditor.gripSize.width + Space.xs)
      for pane in [CGFloat(420), 900] {
        let full = pane - 2 * gutter
        for width in stride(from: CGFloat(200), through: full, by: 2) {
          let places = LibraryScriptEditor.gripCentres(padding: gutter, full: full, width: width, scrollerLane: lane)
          XCTAssertGreaterThanOrEqual(places.leading - half, 0, "padding \(padding), pane \(pane), width \(width)")
          XCTAssertLessThanOrEqual(places.trailing + half, pane, "padding \(padding), pane \(pane), width \(width)")
          let trailing = (places.trailing - half)...(places.trailing + half)
          XCTAssertFalse(trailing.overlaps((gutter + full - lane + 0.5)...(gutter + full - 0.5)))
          XCTAssertLessThanOrEqual(places.leading + half, gutter + (full - width) / 2)
          XCTAssertGreaterThanOrEqual(places.trailing - half, gutter + (full + width) / 2)
        }
      }
    }
  }

  func testEditorTextPopoverShowsItsFooterAtEveryInterfaceSize() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    let store = flushedAtTeardown(AppStore(arguments: ["test", "--data-directory", root.path], defaults: freshDefaults("PopoverFooter")))
    for zoom in [1.0, 1.5, 2.0] {
      store.uiZoom = zoom
      let size = EditorTextPopover.size(zoom: zoom)
      let (window, host) = await LibraryAX.host(EditorTextPopover(store: store), size: size)
      defer { LibraryAX.close(window) }
      let visible = window.convertToScreen(host.convert(host.bounds, to: nil))
      let footer = try XCTUnwrap(LibraryAX.named("Changes only the writing surface.", in: host).first, "footer at \(zoom)")
      let frame = try XCTUnwrap(footer.value(forKey: "accessibilityFrame") as? NSValue).rectValue
      XCTAssertTrue(visible.contains(frame), "footer at \(zoom): \(frame) outside \(visible)")
    }
  }

  // MARK: Markdown edits

  private let scripts = [
    "One.\n\nTwo.\n\nThree.",
    "# Title\n\nOne **bold** line.\n\n## Part\n\nA [link](https://x.y) here.\n",
    "Intro.\n# Heading\n**Bold** start.\n\nEnd.",
    "- first\n- second\n\nAfter the list.\n\n1. one\n2. two\n\nEnd.",
    "Before.\n\n> [!info] Graphic\n> On screen.\n\nAfter.",
    "Line one\nline two\n\n*Italic* paragraph.\n\n[pause]\n\nLast.",
    "Code next.\n\n```\nlet x = 1\n```\n\nAfter code."
  ]

  /// Every Return, letter and Backspace gives a Windows file exactly the Unix file's edit, with "\r\n".
  func testWindowsFilesTakeEveryEditAUnixFileTakes() throws {
    for unix in scripts {
      let windows = unix.replacingOccurrences(of: "\n", with: "\r\n")
      let lf = FormattedMarkdownEditModel(markdown: unix), crlf = FormattedMarkdownEditModel(markdown: windows)
      let shown = lf.rendered().string
      XCTAssertEqual(crlf.rendered().string, shown)
      let length = (shown as NSString).length
      for index in 0...length {
        var edits = [(NSRange(location: index, length: 0), "\n"), (NSRange(location: index, length: 0), "x")]
        if index < length { edits.append((NSRange(location: index, length: 1), "")) }
        for (range, text) in edits {
          let expected = lf.replacing(range, with: text)?.markdown.replacingOccurrences(of: "\n", with: "\r\n")
          XCTAssertEqual(crlf.replacing(range, with: text)?.markdown, expected,
            "\(unix.debugDescription) at \(range) with \(text.debugDescription)")
        }
      }
    }
  }

  func testPastedWindowsLineEndingsAreTakenAsLineBreaks() throws {
    for unix in ["One.\n\nTwo.", "Intro\nline."] {
      for file in [unix, unix.replacingOccurrences(of: "\n", with: "\r\n")] {
        let model = FormattedMarkdownEditModel(markdown: file)
        let at = (model.rendered().string as NSString).length
        let next = try XCTUnwrap(model.replacing(NSRange(location: at, length: 0), with: "\r\nA\r\nB"), file.debugDescription)
        XCTAssertEqual(next.rendered().string, model.rendered().string + "\nA\nB")
        let ending = file.contains("\r\n") ? "\r\n" : "\n"
        XCTAssertEqual(next.markdown, file + ending + "A" + ending + "B")
      }
    }
  }

  func testReturnLeavesAWindowsCalloutWithWindowsLineEndings() throws {
    let unix = "> [!info] Graphic\n> On screen."
    for file in [unix, unix.replacingOccurrences(of: "\n", with: "\r\n")] {
      var model = FormattedMarkdownEditModel(markdown: file)
      for _ in 0..<2 {
        let end = (model.rendered().string as NSString).length
        model = try XCTUnwrap(model.replacing(NSRange(location: end, length: 0), with: "\n"), model.markdown.debugDescription)
      }
      let lf = model.markdown.replacingOccurrences(of: "\r\n", with: "\n")
      XCTAssertFalse(lf.hasSuffix("> "), "left the callout: \(model.markdown.debugDescription)")
      if file.contains("\r\n") {
        XCTAssertFalse(model.markdown.replacingOccurrences(of: "\r\n", with: "").contains("\n"), model.markdown.debugDescription)
      }
    }
  }

  func testTypingIntoADocumentWithOnlyAnEmptyCodeBlockStartsAParagraph() throws {
    for script in ["```\n```", "```\r\n```", "```\n```\r", "~~~\n~~~"] {
      let model = FormattedMarkdownEditModel(markdown: script)
      XCTAssertEqual(model.rendered().string, "", script.debugDescription)
      let typed = try XCTUnwrap(model.replacing(NSRange(location: 0, length: 0), with: "Hello"), script.debugDescription)
      XCTAssertEqual(typed.rendered().string, "Hello")
      let rendered = typed.rendered()
      let font = try XCTUnwrap(rendered.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
      XCTAssertFalse(font.isFixedPitch, typed.markdown.debugDescription)
      for input in ["&", "[pause]", "\n"] {
        let next = try XCTUnwrap(typed.replacing(NSRange(location: rendered.length, length: 0), with: input))
        XCTAssertEqual(next.rendered().string, "Hello" + input)
        XCTAssertEqual(PrompterDocument(markdown: next.markdown).spokenTokens.first?.normalised, "hello")
      }
      XCTAssertTrue(typed.markdown.hasPrefix(script.trimmingCharacters(in: .newlines)), "the hidden block stays")
    }
  }

  func testTypingOnEitherSideOfTheSelectableBreakAfterAnEmptyFence() throws {
    for script in ["```\n```\n", "```\r\n```\r\n"] {
      let model = FormattedMarkdownEditModel(markdown: script)
      XCTAssertEqual(model.rendered().string, "\n")
      for (index, expected) in ["Hello & [pause]\n", "\nHello & [pause]"].enumerated() {
        let typed = try XCTUnwrap(model.replacing(NSRange(location: index, length: 0), with: "Hello & [pause]"))
        XCTAssertEqual(typed.rendered().string, expected)
        let document = PrompterDocument(markdown: typed.markdown)
        XCTAssertEqual(document.blocks.map(\.kind), [.code, .paragraph])
        XCTAssertTrue(document.blocks.flatMap(\.stageDirections).isEmpty)
      }
    }
  }

  func testDeletingFromInsideALongFenceCannotSilenceFollowingText() throws {
    let model = FormattedMarkdownEditModel(markdown: "Before.\n\n``````\nCode text.\n``````\n\nAfter.")
    let shown = model.rendered().string as NSString
    let start = shown.range(of: "text.").location
    let end = NSMaxRange(shown.range(of: "Aft"))
    XCTAssertNil(model.replacing(NSRange(location: start, length: end - start), with: ""))
  }

  func testDeletingAcrossAnEmptyCodeBlockTakesTheWholeBlock() throws {
    let script = "Before.\n\n```\n```\n\nAfter."
    let model = FormattedMarkdownEditModel(markdown: script)
    let shown = model.rendered().string as NSString
    let start = shown.range(of: "ore.").location, end = NSMaxRange(shown.range(of: "Aft"))
    let next = try XCTUnwrap(model.replacing(NSRange(location: start, length: end - start), with: ""))
    XCTAssertEqual(next.rendered().string, "Befer.")
    XCTAssertFalse(next.markdown.contains("```"), next.markdown.debugDescription)
    // Taking one fence of a block that keeps its other is still refused.
    let code = FormattedMarkdownEditModel(markdown: "Code next.\n\n```\nlet x = 1\n```\n\nAfter code.")
    let visible = code.rendered().string as NSString
    let after = visible.range(of: "After").location
    if let lost = code.replacing(NSRange(location: after - 1, length: 2), with: "") {
      XCTAssertEqual(lost.markdown.components(separatedBy: "```").count, 3, lost.markdown.debugDescription)
    }
  }
}
