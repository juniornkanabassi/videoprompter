import XCTest
import AppKit
@testable import VideoPrompter

/// Control-Command-F and Globe-F go through View > Enter Full Screen (`toggleFullScreen:`) to the window in front.
@MainActor final class StandardFullScreenItemTests: XCTestCase {
  private func mainMenu() -> NSMenu {
    let main = NSMenu(title: "Main")
    let view = NSMenu(title: "View")
    view.addItem(NSMenuItem(title: "Show Toolbar", action: #selector(NSWindow.toggleToolbarShown(_:)), keyEquivalent: "t"))
    let viewItem = NSMenuItem(title: "View", action: nil, keyEquivalent: ""); viewItem.submenu = view
    main.addItem(viewItem)
    return main
  }

  func testTheViewMenuGetsEnterFullScreenOnControlCommandF() throws {
    let main = mainMenu()
    let item = try XCTUnwrap(StandardFullScreenItem.ensure(in: main))
    XCTAssertEqual(item.action, #selector(NSWindow.toggleFullScreen(_:)))
    XCTAssertEqual(item.keyEquivalent, "f")
    XCTAssertEqual(item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask), [.control, .command])
    XCTAssertNil(item.target, "sent to the window in front, through the responder chain")
    XCTAssertTrue(main.items[0].submenu!.items.contains(item))
  }

  func testEnsureAddsItOnceAndAgainAfterItIsRemoved() throws {
    let main = mainMenu()
    let first = try XCTUnwrap(StandardFullScreenItem.ensure(in: main))
    XCTAssertTrue(StandardFullScreenItem.ensure(in: main) === first, "never a second copy")
    // SwiftUI rebuilds the View menu without it.
    main.items[0].submenu!.removeItem(first)
    XCTAssertNil(StandardFullScreenItem.find(in: main))
    XCTAssertNotNil(StandardFullScreenItem.ensure(in: main), "and it comes back")
  }

  func testControlCommandFIsTheItemsKeyAndNoKeyHandlerTakesIt() throws {
    let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control, .command],
      timestamp: 0, windowNumber: 0, context: nil, characters: "\u{06}", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
    XCTAssertFalse(AppDelegate.deletesLineWhileTyping(event, in: nil), "the app's key monitor lets it through")
    let panel = PresenterPanel(captureVisible: false)
    defer { panel.close() }
    XCTAssertFalse(panel.handlePassageKey(event), "the presenter's passage keys let it through")
    let main = mainMenu()
    XCTAssertNotNil(StandardFullScreenItem.ensure(in: main))
    let item = try XCTUnwrap(StandardFullScreenItem.find(in: main))
    XCTAssertEqual(item.keyEquivalent, event.charactersIgnoringModifiers, "the keystroke is this item's key equivalent")
    XCTAssertEqual(item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask), event.modifierFlags.intersection(.deviceIndependentFlagsMask))
  }

  func testThePresenterValidatesAndTitlesTheItem() throws {
    let panel = PresenterPanel(captureVisible: false)
    defer { panel.close() }
    let item = NSMenuItem(title: "", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
    XCTAssertTrue(panel.validateMenuItem(item))
    XCTAssertEqual(item.title, "Enter Full Screen")
    XCTAssertTrue(panel.responds(to: #selector(NSWindow.toggleFullScreen(_:))))
  }

  /// The real repair path: the app keeps the item, SwiftUI's rebuild drops it, and the next app update puts it back.
  func testTheRunningRepairPutsItBackAfterARebuild() throws {
    let saved = NSApp.mainMenu
    defer { NSApp.mainMenu = saved }
    let main = mainMenu()
    main.items[0].submenu!.title = "Présentation" // a translated View menu is found by its items
    main.items[0].title = "Présentation"
    NSApp.mainMenu = main
    StandardFullScreenItem.keep()
    let item = try XCTUnwrap(StandardFullScreenItem.find(in: main))
    main.items[0].submenu!.removeItem(item)
    NotificationCenter.default.post(name: NSApplication.didUpdateNotification, object: NSApp)
    XCTAssertNotNil(StandardFullScreenItem.find(in: main), "the next update put it back")
  }
}
