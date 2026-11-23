import AppKit
import PrompterCore
import SwiftUI
import XCTest
@testable import VideoPrompter

extension AppearanceSnapshotTests {
  /// 22 Nov 2026 mockups: the presenter edit box over the camera (option A) and the library editor
  /// with the presenter's spacing, at full width and with the column narrowed.
  func testEditBoxAndEditorColumn() async throws {
    guard let output = ProcessInfo.processInfo.environment["VIDEOPROMPTER_SNAPSHOTS"] else { throw XCTSkip("Opt-in snapshots") }
    let destination = URL(fileURLWithPath: output)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("EditBoxSnapshot-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let defaults = freshDefaults("EditBoxSnapshot")
    let store = flushedAtTeardown(AppStore(arguments: ["test", "--data-directory", root.path], defaults: defaults))
    let script = try String(contentsOf: XCTUnwrap(Bundle.module.url(forResource: "short-200-script", withExtension: "md", subdirectory: "Fixtures")), encoding: .utf8)
    let record = try await store.createScript(title: "200 — Short — Script – What's Stopping PSG's B Team in La Liga", markdown: script)
    store.selectedID = record.id
    store.settings.mode = "Manual"; store.settings.fontSize = 40; store.settings.videoDimming = 0.5
    store.session.present(record: record, settings: store.settings)
    let camera = CameraModel(defaults: defaults), recorder = CameraRecorder(defaults: defaults)
    camera.displayMode = .prompterWithVideo
    let picture = try XCTUnwrap(NSImage(contentsOf: XCTUnwrap(Bundle.module.url(forResource: "presenter-clean", withExtension: "png", subdirectory: "Fixtures"))))
    let draft = PresenterDraft(record: record)
    for (state, reduce) in [("reading", false), ("editing", false), ("editing-reduce-transparency", true)] {
      if state.hasPrefix("editing") { draft.begin(session: store.session) } else { draft.cancel(resuming: false) }
      let view = PresenterView(store: store, session: store.session, draft: draft, camera: camera, startsCamera: false,
        recorder: recorder, shell: PresenterShell(reading: state == "reading"), referencePicture: picture)
        .environment(\.presenterReduceTransparency, reduce)
      try await snapshot(view, name: "edit-box-\(state)", size: .init(width: 1600, height: 1000), scheme: .dark, destination: destination)
    }
    // A bright frame with no dimming, and zebras switched on: the words still read, and no zebra
    // or false colour sits behind them while editing (they come from the live camera, not this still).
    let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1600, pixelsHigh: 900, bitsPerSample: 8,
      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let frame = NSRect(x: 0, y: 0, width: 1600, height: 900)
    NSColor(calibratedWhite: 0.93, alpha: 1).setFill(); frame.fill()
    NSColor(calibratedRed: 1, green: 0.85, blue: 0.6, alpha: 1).setFill()
    NSBezierPath(ovalIn: frame.insetBy(dx: 500, dy: 150)).fill()
    NSGraphicsContext.restoreGraphicsState()
    let bright = NSImage(size: frame.size)
    bright.addRepresentation(rep)
    store.settings.videoDimming = 0
    camera.guides.zebras = true
    draft.begin(session: store.session)
    for (name, image) in [("editing-bright-undimmed", bright), ("editing-zebras-on", picture)] {
      let view = PresenterView(store: store, session: store.session, draft: draft, camera: camera, startsCamera: false,
        recorder: recorder, shell: PresenterShell(reading: false), referencePicture: image)
        .environment(\.presenterReduceTransparency, false)
      try await snapshot(view, name: "edit-box-\(name)", size: .init(width: 1600, height: 1000), scheme: .dark, destination: destination)
    }
    // 200% interface size in a narrow window: the header drops words whole instead of wrapping letters.
    store.uiZoom = 2
    let narrow = PresenterView(store: store, session: store.session, draft: draft, camera: camera, startsCamera: false,
      recorder: recorder, shell: PresenterShell(reading: false), referencePicture: picture)
      .environment(\.presenterReduceTransparency, false)
    try await snapshot(narrow, name: "edit-box-editing-zoom-200-narrow", size: .init(width: 760, height: 900), scheme: .dark, destination: destination)
    store.uiZoom = 1
    camera.guides.zebras = false
    store.settings.videoDimming = 0.5
    draft.cancel(resuming: false)
    let previousAppearance = NSApp.appearance
    defer { NSApp.appearance = previousAppearance }
    NSApp.appearance = NSAppearance(named: .darkAqua)
    store.inspector = false
    store.previewFontSize = 22
    for (name, ems) in [("full", nil), ("narrow", 30.0)] as [(String, Double?)] {
      store.editorColumnEms = ems
      // Straight to the editor, not Home, as after the first open of a session.
      store.homeWasShownThisSession = true; store.selectedID = record.id
      try await snapshot(LibraryView(store: store, camera: camera), name: "editor-column-\(name)", size: .init(width: 1500, height: 950), scheme: .dark, destination: destination)
    }
    XCTAssertEqual(EditorColumn.charactersPerLine(width: 30 * 22, fontName: store.editorFontName, fontSize: 22),
      EditorColumn.charactersPerLine(width: 30 * 22, fontName: "Lexend Deca", fontSize: 22))
  }
}
