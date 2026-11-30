import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  private var statusItem: NSStatusItem?
  private var retainedWindow: NSWindow?
  private weak var lockedWindow: NSWindow?
  private var lockedWindowControls: NSWindow.StyleMask = []
  var keepsMenuBarItem: Bool { UserDefaults.standard.bool(forKey: "keepInMenuBar") }

  override func applicationWillFinishLaunching(_ notification: Notification) {
    super.applicationWillFinishLaunching(notification)
    updateMenuBar(keepsMenuBarItem)
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return !keepsMenuBarItem
  }

  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag && keepsMenuBarItem { showWindow() }
    return true
  }

  func setMenuBarEnabled(_ enabled: Bool) {
    UserDefaults.standard.set(enabled, forKey: "keepInMenuBar")
    updateMenuBar(enabled)
  }

  private func updateMenuBar(_ enabled: Bool) {
    guard enabled else {
      if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
      statusItem = nil
      retainedWindow = nil
      return
    }
    guard statusItem == nil else { return }
    retainedWindow = mainFlutterWindow
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.button?.image = NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: "Osmium")
    item.button?.toolTip = "Osmium"
    let menu = NSMenu()
    menu.addItem(withTitle: "显示 Osmium", action: #selector(showWindow), keyEquivalent: "").target = self
    menu.addItem(withTitle: "退出 Osmium", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "").target = NSApp
    item.menu = menu
    statusItem = item
  }

  func setHostWindowLocked(_ locked: Bool) {
    if locked {
      guard lockedWindow == nil, let window = retainedWindow ?? mainFlutterWindow else { return }
      showWindow()
      lockedWindow = window
      lockedWindowControls = window.styleMask.intersection([.closable, .miniaturizable])
      window.styleMask.subtract(lockedWindowControls)
    } else if let window = lockedWindow {
      window.styleMask.formUnion(lockedWindowControls)
      lockedWindow = nil
      lockedWindowControls = []
    }
  }

  @objc func showWindow() {
    let window = retainedWindow ?? mainFlutterWindow
    if window?.isMiniaturized == true { window?.deminiaturize(nil) }
    window?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
