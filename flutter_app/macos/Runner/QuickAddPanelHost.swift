import Cocoa
import FlutterMacOS

final class QuickAddPanelHost: NSObject, NSWindowDelegate {
  static let channelName = "ink.rea.keytao/quick-add"
  private var panel: NSPanel?
  private var engine: FlutterEngine?
  private var channel: FlutterMethodChannel?
  private var windowChannel: FlutterMethodChannel?
  private var completion: FlutterResult?
  private var waiting: [(request: [String: Any], completion: FlutterResult?)] = []
  private(set) var busy = false
  private var saved = false
  var isOpen: Bool { panel != nil || !waiting.isEmpty }

  func open(_ request: [String: Any], completion: FlutterResult? = nil) {
    waiting.append((request, completion))
    if let panel {
      if panel.isVisible { panel.makeKeyAndOrderFront(nil) }
      return
    }
    presentNext()
  }

  private func presentNext() {
    while panel == nil && !waiting.isEmpty {
      let next = waiting.removeFirst()
      present(next.request, completion: next.completion)
    }
  }

  private func present(_ request: [String: Any], completion: FlutterResult?) {
    let engine = FlutterEngine(name: "KeyTao word tools", project: nil)
    let controller = FlutterViewController(engine: engine, nibName: nil, bundle: nil)
    guard engine.run(withEntrypoint: "quickAddMain") else {
      completion?(FlutterError(code: "QUICK_ADD_START", message: "无法打开词条工具窗口", details: nil))
      return
    }
    let channel = FlutterMethodChannel(name: Self.channelName, binaryMessenger: engine.binaryMessenger)
    var pending: [String: Any]? = request
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(nil); return }
      switch call.method {
      case "takeRequest":
        result(pending)
        pending = nil
      case "setBusy":
        busy = call.arguments as? Bool == true
        self.panel?.standardWindowButton(.closeButton)?.isEnabled = !busy
        result(nil)
      case "close":
        saved = call.arguments as? Bool == true
        result(nil)
        DispatchQueue.main.async { [weak panel = self.panel] in panel?.close() }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    let windowChannel = FlutterMethodChannel(
      name: "ink.rea.keytao/window", binaryMessenger: engine.binaryMessenger)
    windowChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(nil); return }
      if call.method == "closeWindow" {
        result(nil)
        DispatchQueue.main.async { [weak panel = self.panel] in panel?.performClose(nil) }
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 520, height: 460),
      styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
      backing: .buffered, defer: true)
    panel.contentMinSize = NSSize(width: 370, height: 340)
    panel.title = "词条工具"
    panel.isReleasedWhenClosed = false
    panel.isFloatingPanel = true
    panel.animationBehavior = .none
    panel.level = .floating
    panel.hidesOnDeactivate = false
    panel.canHide = false
    panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    panel.delegate = self
    self.engine = engine
    self.channel = channel
    self.windowChannel = windowChannel
    self.completion = completion
    self.panel = panel
    panel.contentViewController = controller
    panel.setContentSize(NSSize(width: 520, height: 460))
    panel.center()
    panel.makeKeyAndOrderFront(nil)
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool { !busy }

  func windowWillClose(_ notification: Notification) {
    guard let panel, notification.object as? NSPanel === panel else { return }
    let finish = completion
    let didSave = saved
    completion = nil
    busy = false
    saved = false
    channel?.setMethodCallHandler(nil)
    channel = nil
    windowChannel?.setMethodCallHandler(nil)
    windowChannel = nil
    panel.delegate = nil
    let closedEngine = engine
    engine = nil
    panel.orderOut(nil)
    DispatchQueue.main.async {
      panel.contentViewController = nil
      closedEngine?.shutDownEngine()
      self.panel = nil
      // Let Cocoa release the closed engine before the next panel sends lifecycle events.
      DispatchQueue.main.async {
        self.presentNext()
        (NSApp.delegate as? AppDelegate)?.quickAddWindowDidClose()
      }
    }
    finish?(didSave)
  }
}
