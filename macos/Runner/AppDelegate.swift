import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  var shutdownChannel: FlutterMethodChannel?
  private var terminating = false
  private var statusItem: NSStatusItem?
  private var entryManaged = false
  private static let quitTimeout: TimeInterval = 20

  func configureWindow(_ window: NSWindow) {
    mainFlutterWindow = window
    guard statusItem == nil else { return }
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    if let button = item.button {
      let image = NSImage(named: NSImage.applicationIconName)?.copy() as? NSImage
      image?.size = NSSize(width: 18, height: 18)
      button.image = image ?? NSImage(systemSymbolName: "rectangle.stack", accessibilityDescription: "Ghost Model Deck")
      button.toolTip = "Ghost Model Deck"
      button.setAccessibilityLabel("Ghost Model Deck")
    }
    let menu = NSMenu()
    let openItem = NSMenuItem(title: "打开 Ghost Model Deck", action: #selector(showMainWindow(_:)), keyEquivalent: "")
    openItem.target = self
    menu.addItem(openItem)
    menu.addItem(.separator())
    let quitItem = NSMenuItem(title: "退出 Ghost Model Deck", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    quitItem.target = NSApp
    menu.addItem(quitItem)
    item.menu = menu
    statusItem = item
    item.isVisible = !entryManaged
    NotificationCenter.default.addObserver(self, selector: #selector(mainWindowWillClose(_:)),
      name: NSWindow.willCloseNotification, object: window)
  }

  func setEntryManaged(_ managed: Bool) -> Bool {
    guard let item = statusItem else { return false }
    entryManaged = managed
    item.isVisible = !managed
    return item.isVisible == !managed
  }

  @objc private func mainWindowWillClose(_ notification: Notification) {
    // 状态栏入口被启动器接管（隐藏）时保持 Dock 与菜单栏：否则启动器断开后
    // 应用没有任何可见入口，成为无法退出的幽灵进程。
    guard statusItem?.isVisible == true else { return }
    NSApp.setActivationPolicy(.accessory)
  }

  @objc func showMainWindow(_ sender: Any?) {
    guard let window = mainFlutterWindow else { return }
    NSApp.setActivationPolicy(.regular)
    if window.isMiniaturized { window.deminiaturize(sender) }
    window.makeKeyAndOrderFront(sender)
    NSApp.activate(ignoringOtherApps: true)
  }

  override func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard let channel = shutdownChannel else { return .terminateNow }
    if terminating { return .terminateLater }
    terminating = true
    var replied = false
    // 每次退出尝试只回复一次：Dart 正常回复、没有处理器或超时都走这里。
    let finish: (Bool, String?) -> Void = { [weak self] finished, message in
      DispatchQueue.main.async {
        guard let self = self, !replied else { return }
        replied = true
        self.terminating = false
        var terminate = finished
        if !finished {
          NSApp.activate(ignoringOtherApps: true)
          let alert = NSAlert()
          alert.messageText = "退出未完成"
          alert.informativeText = (message ?? "受管服务尚未完成收尾。") + "\n可以取消后再次退出重试；仍然无法完成时选择强制退出，运行中的引擎进程可能残留。"
          alert.addButton(withTitle: "取消")
          alert.addButton(withTitle: "强制退出")
          terminate = alert.runModal() == .alertSecondButtonReturn
        }
        sender.reply(toApplicationShouldTerminate: terminate)
      }
    }
    let timeout = DispatchWorkItem { finish(false, "收尾超过 \(Int(AppDelegate.quitTimeout)) 秒仍未完成。") }
    DispatchQueue.main.asyncAfter(deadline: .now() + AppDelegate.quitTimeout, execute: timeout)
    channel.invokeMethod("prepareToQuit", arguments: nil) { result in
      timeout.cancel()
      // Dart 侧尚未注册退出处理器（例如启动早期）时没有受管服务需要收尾。
      if let object = result as AnyObject?, object === FlutterMethodNotImplemented as AnyObject {
        finish(true, nil)
        return
      }
      finish(result as? Bool == true, (result as? FlutterError)?.message)
    }
    return .terminateLater
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    showMainWindow(sender)
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
