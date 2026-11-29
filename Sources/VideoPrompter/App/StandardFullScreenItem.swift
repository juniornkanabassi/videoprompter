import AppKit

/// View > Enter Full Screen, as in any Mac app: Control-Command-F (and the system's Globe-F, which uses this item)
/// sends `toggleFullScreen:` to the window in front. AppKit adds this item itself, but SwiftUI rebuilds the main menu
/// (when a View item's enabled state changes, say) and the item was gone, so only the green button worked. It is put
/// back whenever it is missing; the window answers it as usual (the presenter through PresenterPanel).
@MainActor enum StandardFullScreenItem {
  static let action = #selector(NSWindow.toggleFullScreen(_:))
  private static var observer: NSObjectProtocol?

  static func keep() {
    if let menu = NSApp.mainMenu { ensure(in: menu) }
    guard observer == nil else { return }
    observer = NotificationCenter.default.addObserver(forName: NSApplication.didUpdateNotification, object: nil, queue: .main) { _ in
      MainActor.assumeIsolated { if let menu = NSApp.mainMenu { ensure(in: menu) } }
    }
  }

  /// The item that sends `toggleFullScreen:`, added to the View menu when no item anywhere in `main` sends it yet.
  @discardableResult static func ensure(in main: NSMenu) -> NSMenuItem? {
    if let existing = find(in: main) { return existing }
    // The View menu, found by what it holds (toolbar and sidebar items), so a translated title still works.
    let anchors = [#selector(NSWindow.toggleToolbarShown(_:)), #selector(NSSplitViewController.toggleSidebar(_:))]
    guard let view = main.items.compactMap(\.submenu).first(where: { menu in menu.items.contains { $0.action.map(anchors.contains) ?? false } })
      ?? main.items.first(where: { $0.title == "View" })?.submenu else { return nil }
    let item = NSMenuItem(title: "Enter Full Screen", action: action, keyEquivalent: "f")
    item.keyEquivalentModifierMask = [.control, .command]
    item.target = nil // the responder chain: the key window, as in any Mac app
    if view.items.last.map({ !$0.isSeparatorItem }) ?? false { view.addItem(.separator()) }
    view.addItem(item)
    return item
  }

  static func find(in menu: NSMenu) -> NSMenuItem? {
    for item in menu.items {
      if item.action == action { return item }
      if let sub = item.submenu, let found = find(in: sub) { return found }
    }
    return nil
  }
}
