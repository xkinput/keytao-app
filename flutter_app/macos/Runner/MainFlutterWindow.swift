import Cocoa
import CoreText
import FlutterMacOS
import UniformTypeIdentifiers

class MainFlutterWindow: NSWindow {
  private(set) var isOpen = false
  private var themeSharePicker: NSSharingServicePicker?
  private var windowChannel: FlutterMethodChannel?
  private var quickAddChannel: FlutterMethodChannel?
  private var pendingAppUrl: String?
  private var flutterAppUrlReady = false
  private let fontQueue = DispatchQueue(label: "ink.rea.keytao.system-fonts", qos: .userInitiated)
  private let accessibilityQueue = DispatchQueue(
    label: "ink.rea.keytao.ime-accessibility", qos: .userInitiated)

  func showMain(url: String? = nil) {
    isOpen = true
    if windowChannel == nil { startFlutter() }
    if isMiniaturized { deminiaturize(nil) }
    makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    if let url {
      if flutterAppUrlReady {
        windowChannel?.invokeMethod("openAppUrl", arguments: url)
      } else {
        pendingAppUrl = url
      }
    }
  }

  override func close() {
    isOpen = false
    super.close()
  }

  private func startFlutter() {
    let windowController = FlutterViewController()
    self.contentViewController = windowController
    self.contentMinSize = NSSize(width: 720, height: 520)
    self.setContentSize(NSSize(width: 900, height: 680))
    self.center()
    RegisterGeneratedPlugins(registry: windowController)

    let channel = FlutterMethodChannel(
      name: "ink.rea.keytao/window",
      binaryMessenger: windowController.engine.binaryMessenger
    )
    self.windowChannel = channel
    let quickAdd = FlutterMethodChannel(
      name: QuickAddPanelHost.channelName, binaryMessenger: windowController.engine.binaryMessenger)
    quickAddChannel = quickAdd
    quickAdd.setMethodCallHandler { call, result in
      guard call.method == "open", let request = call.arguments as? [String: Any],
        let delegate = NSApp.delegate as? AppDelegate
      else { result(FlutterMethodNotImplemented); return }
      delegate.quickAdd.open(request, completion: result)
    }
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "takeAppUrl":
        self?.flutterAppUrlReady = true
        let url = self?.pendingAppUrl
        self?.pendingAppUrl = nil
        result(url)
      case "checkImeAccessibilityStatus", "requestImeAccessibilityPermission",
        "restartImeForAccessibility":
        guard let self else {
          result(FlutterError(code: "window_unavailable", message: nil, details: nil))
          return
        }
        self.handleImeAccessibility(call.method, result: result)
      case "setTitle":
        guard let title = call.arguments as? String else {
          result(FlutterMethodNotImplemented)
          return
        }
        self?.title = title
        result(nil)
      case "closeWindow":
        result(nil)
        DispatchQueue.main.async { [weak self] in
          (NSApp.keyWindow ?? self)?.performClose(nil)
        }
      case "shareThemeFile":
        self?.shareThemeFile(call.arguments, result: result)
      case "pickLocalSchemeSource":
        self?.pickLocalSchemeSource(result: result)
      case "resolveSystemFontFamily":
        guard let self, let arguments = call.arguments as? [String: String],
          let family = arguments["family"], !family.isEmpty
        else {
          result(nil)
          return
        }
        self.fontQueue.async {
          let resolved = Self.resolveSystemFontFamily(family, path: arguments["path"])
          DispatchQueue.main.async { result(resolved) }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private static let imeBundleID = "ink.rea.inputmethod.keytao"
  private static let imeAppURL = URL(
    fileURLWithPath: "/Library/Input Methods/KeyTao.app")
  private static let imeExecutable = URL(
    fileURLWithPath: "/Library/Input Methods/KeyTao.app/Contents/MacOS/KeyTaoIME")
  private static let imeAccessibilityRequestNotification = Notification.Name(
    "ink.rea.inputmethod.keytao.accessibility-request")
  private static let imeAccessibilityRefreshNotification = Notification.Name(
    "ink.rea.inputmethod.keytao.accessibility-refresh")

  private struct ImeSnapshot: Decodable {
    let pid: Int32
    let trusted: Bool
    let postEventAccess: Bool
    let updatedAt: Int64
  }

  private enum ImeAccessibilityError: Error {
    case timedOut, liveStatusUnavailable, restartFailed
  }

  private func handleImeAccessibility(_ method: String, result: @escaping FlutterResult) {
    accessibilityQueue.async {
      do {
        if method == "requestImeAccessibilityPermission" {
          try Self.ensureImeRunningDetached()
          // Ask the running IME process itself to trigger the TCC prompt so macOS
          // attributes Accessibility permission strictly to the IME bundle instead
          // of adding a duplicate entry for the main Flutter app.
          DistributedNotificationCenter.default().postNotificationName(
            Self.imeAccessibilityRequestNotification,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
          )
          DispatchQueue.main.async {
            let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
            if let url { NSWorkspace.shared.open(url) }
            result(true)
          }
          return
        }
        if method == "restartImeForAccessibility" {
          let running = NSRunningApplication.runningApplications(withBundleIdentifier: Self.imeBundleID)
          guard running.map({ $0.terminate() || $0.isTerminated }).allSatisfy({ $0 }) else {
            throw ImeAccessibilityError.restartFailed
          }
          // Give the input method host time to observe the exit before relaunching.
          Thread.sleep(forTimeInterval: 0.3)
        }
        let status = try Self.checkImeAccessibilityStatus()
        DispatchQueue.main.async { result(status) }
      } catch {
        DispatchQueue.main.async {
          result(FlutterError(code: "ime_accessibility", message: String(describing: error), details: nil))
        }
      }
    }
  }

  private static func ensureImeRunningDetached() throws {
    guard FileManager.default.fileExists(atPath: imeExecutable.path) else { return }
    if !NSRunningApplication.runningApplications(withBundleIdentifier: imeBundleID).isEmpty {
      return
    }
    let semaphore = DispatchSemaphore(value: 0)
    var launchError: Error?
    let config = NSWorkspace.OpenConfiguration()
    config.activates = false
    config.addsToRecentItems = false
    NSWorkspace.shared.openApplication(at: imeAppURL, configuration: config) { _, error in
      launchError = error
      semaphore.signal()
    }
    if semaphore.wait(timeout: .now() + 3) != .success {
      throw ImeAccessibilityError.timedOut
    }
    if let launchError { throw launchError }
    // Wait briefly for the freshly launched IME process to register its observers and snapshot.
    let deadline = Date().addingTimeInterval(1.5)
    while Date() < deadline {
      if readLiveImeSnapshot() != nil { return }
      Thread.sleep(forTimeInterval: 0.05)
    }
  }

  private static func readLiveImeSnapshot() -> ImeSnapshot? {
    let url = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/keytao/.keytao-ime-accessibility.json")
    guard let data = try? Data(contentsOf: url),
      let snapshot = try? JSONDecoder().decode(ImeSnapshot.self, from: data),
      snapshot.pid > 0, kill(snapshot.pid, 0) == 0
    else {
      return nil
    }
    var path = [CChar](repeating: 0, count: 4096)
    guard proc_pidpath(snapshot.pid, &path, UInt32(path.count)) > 0,
      String(cString: path) == imeExecutable.path
    else {
      return nil
    }
    return snapshot
  }

  private static func checkImeAccessibilityStatus() throws -> [String: Bool] {
    guard FileManager.default.fileExists(atPath: imeExecutable.path) else {
      return ["installed": false, "trusted": false, "effective": false, "needsRestart": false]
    }
    try ensureImeRunningDetached()
    let previousUpdatedAt = readLiveImeSnapshot()?.updatedAt ?? 0
    DistributedNotificationCenter.default().postNotificationName(
      imeAccessibilityRefreshNotification,
      object: nil,
      userInfo: nil,
      deliverImmediately: true
    )
    let deadline = Date().addingTimeInterval(0.6)
    var liveSnapshot = readLiveImeSnapshot()
    while Date() < deadline {
      if let current = readLiveImeSnapshot(), current.updatedAt > previousUpdatedAt {
        liveSnapshot = current
        break
      }
      Thread.sleep(forTimeInterval: 0.05)
    }
    if liveSnapshot == nil {
      liveSnapshot = readLiveImeSnapshot()
    }
    guard let snapshot = liveSnapshot else {
      throw ImeAccessibilityError.liveStatusUnavailable
    }
    let needsRestart = snapshot.trusted && !snapshot.postEventAccess
    return [
      "installed": true,
      "trusted": snapshot.trusted,
      "effective": snapshot.trusted && snapshot.postEventAccess,
      "needsRestart": needsRestart,
    ]
  }

  private static func resolveSystemFontFamily(_ family: String, path: String?) -> String? {
    let key = kCTFontFamilyNameAttribute
    let descriptor = CTFontDescriptorCreateWithAttributes([key: family] as CFDictionary)
    let mandatory = NSSet(object: key) as CFSet
    func matchedFamily() -> String? {
      guard let match = CTFontDescriptorCreateMatchingFontDescriptor(descriptor, mandatory),
        let canonical = CTFontDescriptorCopyAttribute(match, key) as? String
      else {
        return nil
      }
      if canonical == family ||
        (CTFontDescriptorCopyLocalizedAttribute(match, key, nil) as? String) == family
      {
        return canonical
      }
      let font = CTFontCreateWithFontDescriptor(match, 0, nil)
      return hasFamilyName(family, in: font) ? canonical : nil
    }
    if let canonical = matchedFamily() { return canonical }
    guard let path else { return nil }
    CTFontManagerRegisterFontsForURL(URL(fileURLWithPath: path) as CFURL, .process, nil)
    return matchedFamily()
  }

  // CoreText returns one localized name. The name table also covers other locales.
  private static func hasFamilyName(_ family: String, in font: CTFont) -> Bool {
    guard let table = CTFontCopyTable(font, CTFontTableTag(kCTFontTableName), []) as Data?,
      table.count >= 6
    else { return false }
    func uint16(at offset: Int) -> Int {
      Int(table[offset]) << 8 | Int(table[offset + 1])
    }
    let count = uint16(at: 2)
    let storage = uint16(at: 4)
    guard 6 + count * 12 <= storage, storage <= table.count else { return false }
    for index in 0..<count {
      let record = 6 + index * 12
      let nameID = uint16(at: record + 6)
      guard nameID == 1 || nameID == 16 || nameID == 21 else { continue }
      let platform = uint16(at: record)
      let encodingID = uint16(at: record + 2)
      let encoding: String.Encoding
      switch platform {
      case 0, 3:
        let legacyWindowsCodepages: [Int: UInt32] = [3: 936, 4: 950, 5: 949]
        if platform == 3, let codepage = legacyWindowsCodepages[encodingID] {
          let cfEncoding = CFStringConvertWindowsCodepageToEncoding(codepage)
          encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
        } else {
          encoding = .utf16BigEndian
        }
      case 1:
        guard encodingID <= 32, CFStringIsEncodingAvailable(CFStringEncoding(encodingID)) else {
          continue
        }
        let rawEncoding = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(encodingID))
        encoding = String.Encoding(rawValue: rawEncoding)
      default:
        continue
      }
      let start = storage + uint16(at: record + 10)
      let end = start + uint16(at: record + 8)
      guard end <= table.count else { continue }
      if String(data: table[start..<end], encoding: encoding) == family { return true }
    }
    return false
  }

  private func shareThemeFile(_ arguments: Any?, result: FlutterResult) {
    guard let arguments = arguments as? [String: Any],
      let fileName = arguments["fileName"] as? String,
      let json = arguments["json"] as? String
    else {
      result(FlutterError(code: "INVALID_THEME_FILE", message: "分享文件无效", details: nil))
      return
    }
    let suffix: String
    let maxBytes: Int
    if fileName.hasSuffix(".keytao-theme.json") {
      suffix = ".keytao-theme.json"
      maxBytes = 64 * 1024
    } else if fileName.hasSuffix(".keytao-keyboard.json") {
      suffix = ".keytao-keyboard.json"
      maxBytes = 384 * 1024
    } else {
      result(FlutterError(code: "INVALID_THEME_FILE", message: "分享文件无效", details: nil))
      return
    }
    let id = String(fileName.dropLast(suffix.count))
    let data = Data(json.utf8)
    guard (3...64).contains(id.count),
      id.range(of: "\\A[a-z0-9][a-z0-9_-]*(\\.[a-z0-9_-]+)*\\z", options: .regularExpression) != nil,
      data.count <= maxBytes, let view = contentView
    else {
      result(FlutterError(code: "INVALID_THEME_FILE", message: "分享文件无效或超出大小限制", details: nil))
      return
    }
    let manager = FileManager.default
    let directory = manager.temporaryDirectory
      .appendingPathComponent("theme-share-\(UUID().uuidString)", isDirectory: true)
    do {
      try manager.createDirectory(at: directory, withIntermediateDirectories: false)
      let file = directory.appendingPathComponent(fileName)
      try data.write(to: file, options: .atomic)
      let picker = NSSharingServicePicker(items: [file])
      themeSharePicker = picker
      picker.show(relativeTo: NSRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1),
        of: view, preferredEdge: .minY)
      result(nil)
    } catch {
      try? manager.removeItem(at: directory)
      result(FlutterError(code: "THEME_SHARE_FAILED", message: error.localizedDescription, details: nil))
    }
  }

  private func pickLocalSchemeSource(result: @escaping FlutterResult) {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.resolvesAliases = true
    if #available(macOS 11.0, *) {
      let sevenZip = UTType(filenameExtension: "7z")
        ?? UTType(importedAs: "org.7-zip.7-zip-archive", conformingTo: .archive)
      panel.allowedContentTypes = [.zip, sevenZip]
    } else {
      panel.allowedFileTypes = ["zip", "7z"]
    }
    panel.beginSheetModal(for: self) { response in
      guard response == .OK, let url = panel.url else {
        result(nil)
        return
      }
      result(url.path)
    }
  }
}
