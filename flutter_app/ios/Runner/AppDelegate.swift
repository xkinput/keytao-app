import AVFoundation
import AudioToolbox
import Flutter
import CryptoKit
import UIKit
import UniformTypeIdentifiers

enum KeyTaoIOSBundledData {
  // Every version of default-keyboard.yaml shipped since iOS layout seeding began.
  static let legacyDefaultKeyboardHashes: Set<String> = [
    "d4bc138744096264fac805d286c96d92e0841339c0f78745dd71b1d41a273957",
    "34475509153894fcd8e53f5d21b1f6d0852b800731d670e9cfe7694cdf64df2c",
    "25ae1b176617c64fec16a55b73c9faae8abd17c3eba12d1fc67ec9f66364b854",
    "3ebe95295376bfeffb79c0106f86bc7e3d8631311dae0c595d330ed4c1b2805c",
    "e4d7aa7445ac138286941d095017ee7d9e397ecc5501cfb744482835538e5329",
    "cea5f21a618e959d230a637aa6350506dbeb6e7c22bcd2ecca5147adb004cc7a",
    "169d17974591052bd9e4481f45d1f442acfb6c0d376fb6a8aa283dc37520fb78",
    "046288ffa66825452485199a9c5d5fba0f1de5c6d6e50d9ea1c21acc09aa90ab",
    "7168cea0f730954a7d93f748275fd7f6c3f82f83ced681e9aff4fa60d870a9a4",
    "eeb40d355a81a536b3b3bb2d11b5ea889f0ea656220b956bda9e45f1e11caf31",
    "6f34882fe10e215dd0351c5e8e990e9b2ed40afb351668ca2104ab49e8da2549",
    "3fc4b50a4ddf2a37f24d63671f788414e32776f78334ae741444eaaade513a66",
    "eb7d1c456fcd78bc8505aed56ad4dad2d491327f1fbe7fce90fe1a1d438b0a09",
    "6d6dd33d7c28255a08bb7a5baa170a8fd58c58a45c60441b6c00af2aec25d1b4",
    "857d930fe2ac0ef2df587a2550fe421c27def0e9bce3ab7ea7abd9ed8382877d",
    "d0e665d23172a11c465a3666c506e28208de74445c0d9313f4013cfc56108d20",
  ]

  static func shouldRefreshRimeData(
    storedStamp: String?, bundleStamp: String, hasDefaultYaml: Bool
  ) -> Bool {
    !hasDefaultYaml || storedStamp != bundleStamp
  }

  static func shouldRefreshKeyboard(
    existingHash: String?, bundledHash: String, seededHash: String?
  ) -> Bool {
    guard let existingHash else { return true }
    if existingHash == bundledHash { return false }
    let seed = seededHash?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return seed.isEmpty
      ? legacyDefaultKeyboardHashes.contains(existingHash)
      : existingHash == seed
  }

  static func sha256(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  static func refreshRimeData(from source: URL, to destination: URL, bundleStamp: String) throws {
    let manager = FileManager.default
    let parent = destination.deletingLastPathComponent()
    let backup = parent.appendingPathComponent(".rime-data-previous", isDirectory: true)
    let staging = parent.appendingPathComponent(".rime-data-staging", isDirectory: true)
    if !manager.fileExists(atPath: destination.path), manager.fileExists(atPath: backup.path) {
      try manager.moveItem(at: backup, to: destination)
    }
    if manager.fileExists(atPath: staging.path) {
      try manager.removeItem(at: staging)
    }
    let stampURL = destination.appendingPathComponent(".bundled-version")
    let storedStamp = try? String(contentsOf: stampURL, encoding: .utf8)
    guard shouldRefreshRimeData(
      storedStamp: storedStamp, bundleStamp: bundleStamp,
      hasDefaultYaml: manager.fileExists(atPath: destination.appendingPathComponent("default.yaml").path)
    ) else {
      try? manager.removeItem(at: backup)
      return
    }
    defer { try? manager.removeItem(at: staging) }
    try manager.copyItem(at: source, to: staging)
    let stagedStamp = staging.appendingPathComponent(".bundled-version")
    if manager.fileExists(atPath: stagedStamp.path) {
      try manager.removeItem(at: stagedStamp)
    }
    let replacing = manager.fileExists(atPath: destination.path)
    if manager.fileExists(atPath: backup.path) {
      try manager.removeItem(at: backup)
    }
    do {
      if replacing {
        _ = try manager.replaceItemAt(
          destination, withItemAt: staging, backupItemName: backup.lastPathComponent,
          options: [.withoutDeletingBackupItem]
        )
      } else {
        try manager.moveItem(at: staging, to: destination)
      }
      // Publishing the stamp last makes an interrupted replacement retryable.
      try bundleStamp.write(to: stampURL, atomically: true, encoding: .utf8)
    } catch {
      if manager.fileExists(atPath: backup.path) {
        if manager.fileExists(atPath: destination.path) {
          _ = try? manager.replaceItemAt(destination, withItemAt: backup)
        } else {
          try? manager.moveItem(at: backup, to: destination)
        }
      }
      throw error
    }
    try? manager.removeItem(at: backup)
  }

  static func seedKeyboard(from source: URL, userRoot: URL) throws {
    let manager = FileManager.default
    let keyboard = userRoot.appendingPathComponent("keyboard.yaml")
    let seed = userRoot.appendingPathComponent(".keyboard.seed")
    let bundled = try String(contentsOf: source, encoding: .utf8)
    let bundledHash = sha256(bundled)
    var existingHash: String?
    if manager.fileExists(atPath: keyboard.path) {
      guard let existing = try? String(contentsOf: keyboard, encoding: .utf8) else { return }
      if !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        existingHash = sha256(existing)
      }
    }
    let seededHash = try? String(contentsOf: seed, encoding: .utf8)
    if shouldRefreshKeyboard(
      existingHash: existingHash, bundledHash: bundledHash, seededHash: seededHash
    ) {
      try bundled.write(to: keyboard, atomically: true, encoding: .utf8)
      try bundledHash.write(to: seed, atomically: true, encoding: .utf8)
    } else if existingHash == bundledHash,
      seededHash?.trimmingCharacters(in: .whitespacesAndNewlines) != bundledHash {
      try bundledHash.write(to: seed, atomically: true, encoding: .utf8)
    }
  }
}

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate, UIDocumentPickerDelegate {
  private enum PendingLocalImportKind {
    case directory
    case archive
    case either
  }

  private var iosChannel: FlutterMethodChannel?
  private var appLinkChannel: FlutterMethodChannel?
  private var appleBillingChannel: FlutterMethodChannel?
  private var appleBilling: KeyTaoStoreKitBilling?
  private var pendingAppUrl: String?
  private var appLinksReady = false

  static func isSupportedAppUrl(_ url: URL) -> Bool {
    url.scheme?.lowercased() == "keytao" && url.host?.lowercased() == "ime"
  }

  func receiveAppUrl(_ url: URL, in windowScene: UIWindowScene? = nil) -> Bool {
    if KeyTaoVoiceService.shared.handleIncomingURL(url, in: windowScene) {
      return true
    }
    guard Self.isSupportedAppUrl(url) else {
      return false
    }
    if appLinksReady {
      appLinkChannel?.invokeMethod("openAppUrl", arguments: url.absoluteString)
    } else {
      pendingAppUrl = url.absoluteString
    }
    return true
  }
  private let pathsQueue = DispatchQueue(label: "ink.rea.keytao-app.paths")
  private var preparedPaths: [String: String]?
  private var pendingDirectoryImport: FlutterResult?
  private var pendingSchemeExport: FlutterResult?
  private var pendingImportKind: PendingLocalImportKind?
  private var previewSoundPlayer: AVAudioPlayer?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    if let url = launchOptions?[.url] as? URL, KeyTaoVoiceURL.isDictateURL(url) {
      _ = KeyTaoVoiceService.shared.handleIncomingURL(url)
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func applicationWillTerminate(_ application: UIApplication) {
    KeyTaoVoiceService.shared.handleWillTerminate()
    super.applicationWillTerminate(application)
  }

  override func application(
    _ app: UIApplication,
    open url: URL,
    options: [UIApplication.OpenURLOptionsKey: Any] = [:]
  ) -> Bool {
    if receiveAppUrl(url) {
      return true
    }
    return super.application(app, open: url, options: options)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let billingChannel = FlutterMethodChannel(
      name: "keytao/billing/apple", binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    appleBillingChannel = billingChannel
    let billing = KeyTaoStoreKitBilling(channel: billingChannel)
    appleBilling = billing
    billingChannel.setMethodCallHandler { [weak billing] call, result in
      guard let billing else { return result(FlutterMethodNotImplemented) }
      billing.handle(call, result: result)
    }
    let links = FlutterMethodChannel(
      name: "keytao/app-links", binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    appLinkChannel = links
    links.setMethodCallHandler { [weak self] call, result in
      guard call.method == "takeAppUrl", let self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.appLinksReady = true
      result(self.pendingAppUrl)
      self.pendingAppUrl = nil
    }
    let channel = FlutterMethodChannel(
      name: "keytao/ios",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    iosChannel = channel
    channel.setMethodCallHandler { [self] call, result in
      switch call.method {
      case "keyboardStatus":
        result(Self.keyboardStatus())
      case "getPaths":
        pathsQueue.async {
          do {
            let paths = try self.preparedPaths ?? Self.preparePaths()
            self.preparedPaths = paths
            DispatchQueue.main.async { result(paths) }
          } catch {
            let failure = FlutterError(
              code: "GET_PATHS_FAILED", message: error.localizedDescription, details: nil
            )
            DispatchQueue.main.async { result(failure) }
          }
        }
      case "openUrl":
        guard let arguments = call.arguments as? [String: Any],
          let value = arguments["url"] as? String,
          let url = URL(string: value), let scheme = url.scheme, !scheme.isEmpty
        else {
          result(FlutterError(
            code: "INVALID_URL", message: "Expected an absolute URL.", details: nil
          ))
          return
        }
        UIApplication.shared.open(url, options: [:]) { opened in
          result(opened ? nil : FlutterError(
            code: "OPEN_URL_FAILED", message: "Cannot open URL.", details: nil
          ))
        }
      case "openSettings":
        UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!, options: [:]) {
          opened in
          result(opened ? nil : FlutterError(
            code: "OPEN_SETTINGS_FAILED", message: "Cannot open app Settings.", details: nil
          ))
        }
      case "importLocalSchemeDirectory":
        presentLocalSchemePicker(result, kind: .directory)
      case "importLocalSchemeArchive":
        presentLocalSchemePicker(result, kind: .archive)
      case "importLocalSchemeSource":
        presentLocalSchemePicker(result, kind: .either)
      case "saveSchemeZip":
        saveSchemeZip(call.arguments, result: result)
      case "shareThemeFile":
        shareThemeFile(call.arguments, result: result)
      case "previewKeySound":
        previewKeySound(call.arguments, result: result)
      case "voiceStatus":
        result(KeyTaoVoiceService.shared.voiceStatusDictionary())
      case "setVoiceInputEnabled":
        KeyTaoVoiceService.shared.setVoiceInputEnabled(call.arguments, result: result)
      case "requestVoicePermission":
        KeyTaoVoiceService.shared.requestVoicePermission(result: result)
      case "endVoiceWarmSession":
        KeyTaoVoiceService.shared.endVoiceWarmSession(result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private static func keyboardStatus() -> [String: Any] {
    guard let bundleIdentifier = Bundle.main.bundleIdentifier else {
      return ["enabled": false, "fullAccess": NSNull()]
    }
    let keyboardIdentifier = bundleIdentifier + ".keyboard"
    let enabled: Bool
    if let keyboards = UserDefaults.standard.object(forKey: "AppleKeyboards") as? [String] {
      enabled = keyboards.contains(keyboardIdentifier)
    } else {
      let identifierSelector = NSSelectorFromString("identifier")
      enabled = UITextInputMode.activeInputModes.contains { mode in
        let object = mode as NSObject
        guard object.responds(to: identifierSelector) else { return false }
        return object.value(forKey: "identifier") as? String == keyboardIdentifier
      }
    }
    let group = KeyTaoIOSAppGroup.resolve()
    let fullAccess: Any = enabled
      ? (group?.defaults?.bool(forKey: "keyboardFullAccess") == true) as Any
      : NSNull()
    return [
      "enabled": enabled,
      "fullAccess": fullAccess,
      "appGroupAvailable": group != nil,
    ]
  }

  private func previewKeySound(_ arguments: Any?, result: @escaping FlutterResult) {
    let args = arguments as? [String: Any]
    let path = (args?["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let volume = Float(min(max((args?["volume"] as? Double) ?? 1.0, 0.0), 1.0))
    if path.isEmpty {
      AudioServicesPlaySystemSound(1104)
      result(nil)
      return
    }
    let url = URL(fileURLWithPath: path)
    guard FileManager.default.fileExists(atPath: url.path) else {
      AudioServicesPlaySystemSound(1104)
      result(nil)
      return
    }
    do {
      try AVAudioSession.sharedInstance().setCategory(.ambient, options: [.mixWithOthers])
      try AVAudioSession.sharedInstance().setActive(true)
      let player = try AVAudioPlayer(contentsOf: url)
      player.volume = volume
      player.prepareToPlay()
      player.play()
      previewSoundPlayer = player
    } catch {
      AudioServicesPlaySystemSound(1104)
    }
    result(nil)
  }

  private func shareThemeFile(_ arguments: Any?, result: @escaping FlutterResult) {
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
      data.count <= maxBytes
    else {
      result(FlutterError(code: "INVALID_THEME_FILE", message: "分享文件无效或超出大小限制", details: nil))
      return
    }
    guard var presenter = UIApplication.shared.connectedScenes
      .compactMap({ $0 as? UIWindowScene })
      .filter({ $0.activationState == .foregroundActive })
      .flatMap({ $0.windows })
      .first(where: { $0.isKeyWindow })?.rootViewController
    else {
      result(FlutterError(code: "SHARE_UNAVAILABLE", message: "无法打开分享面板", details: nil))
      return
    }
    while let presented = presenter.presentedViewController { presenter = presented }
    let manager = FileManager.default
    let directory = manager.temporaryDirectory
      .appendingPathComponent("theme-share-\(UUID().uuidString)", isDirectory: true)
    do {
      try manager.createDirectory(at: directory, withIntermediateDirectories: false)
      let file = directory.appendingPathComponent(fileName)
      try data.write(to: file, options: .atomic)
      let activity = UIActivityViewController(activityItems: [file], applicationActivities: nil)
      activity.completionWithItemsHandler = { _, _, _, _ in try? manager.removeItem(at: directory) }
      activity.popoverPresentationController?.sourceView = presenter.view
      activity.popoverPresentationController?.sourceRect = CGRect(
        x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1
      )
      presenter.present(activity, animated: true) { result(nil) }
    } catch {
      try? manager.removeItem(at: directory)
      result(FlutterError(code: "THEME_SHARE_FAILED", message: error.localizedDescription, details: nil))
    }
  }

  private func documentPickerPresenter(result: FlutterResult) -> UIViewController? {
    guard pendingDirectoryImport == nil, pendingSchemeExport == nil else {
      result(FlutterError(code: "DIRECTORY_PICKER_OPEN", message: "文件选择器已打开", details: nil))
      return nil
    }
    guard var presenter = UIApplication.shared.connectedScenes
      .compactMap({ $0 as? UIWindowScene })
      .filter({ $0.activationState == .foregroundActive })
      .flatMap({ $0.windows })
      .first(where: { $0.isKeyWindow })?.rootViewController
    else {
      result(FlutterError(code: "DIRECTORY_PICKER_UNAVAILABLE", message: "无法打开文件选择器", details: nil))
      return nil
    }
    while let presented = presenter.presentedViewController {
      presenter = presented
    }
    return presenter
  }

  private func saveSchemeZip(_ arguments: Any?, result: @escaping FlutterResult) {
    guard let presenter = documentPickerPresenter(result: result) else { return }
    guard let args = arguments as? [String: Any], let path = args["path"] as? String else {
      result(FlutterError(code: "INVALID_SCHEME_ZIP", message: "方案导出文件无效", details: nil))
      return
    }
    let source = URL(fileURLWithPath: path).resolvingSymlinksInPath()
    guard source.pathExtension == "zip",
      source.deletingLastPathComponent().lastPathComponent.hasPrefix("keytao-scheme-export-"),
      FileManager.default.fileExists(atPath: source.path)
    else {
      result(FlutterError(code: "INVALID_SCHEME_ZIP", message: "方案导出文件无效", details: nil))
      return
    }
    let picker = UIDocumentPickerViewController(forExporting: [source], asCopy: true)
    picker.delegate = self
    pendingSchemeExport = result
    presenter.present(picker, animated: true)
  }

  private func presentLocalSchemePicker(
    _ result: @escaping FlutterResult, kind: PendingLocalImportKind
  ) {
    guard let presenter = documentPickerPresenter(result: result) else { return }
    let sevenZip = UTType(filenameExtension: "7z")
      ?? UTType(importedAs: "org.7-zip.7-zip-archive", conformingTo: .archive)
    let archiveTypes: [UTType] = [.zip, sevenZip]
    let contentTypes: [UTType]
    switch kind {
    case .directory:
      contentTypes = [.folder]
    case .archive:
      contentTypes = archiveTypes
    case .either:
      contentTypes = [.folder] + archiveTypes
    }
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes)
    picker.delegate = self
    picker.allowsMultipleSelection = false
    pendingDirectoryImport = result
    pendingImportKind = kind
    presenter.present(picker, animated: true)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    if let result = pendingSchemeExport {
      pendingSchemeExport = nil
      result(false)
      return
    }
    let result = pendingDirectoryImport
    pendingDirectoryImport = nil
    pendingImportKind = nil
    result?(nil)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    if let result = pendingSchemeExport {
      pendingSchemeExport = nil
      result(!urls.isEmpty)
      return
    }
    guard let result = pendingDirectoryImport else { return }
    let kind = pendingImportKind ?? .directory
    guard let source = urls.first else {
      pendingDirectoryImport = nil
      pendingImportKind = nil
      result(nil)
      return
    }
    pathsQueue.async {
      let response: Any
      do {
        switch kind {
        case .archive:
          response = try Self.copyLocalSchemeArchive(source)
        case .directory:
          response = try Self.copyLocalSchemeDirectory(source)
        case .either:
          response = try Self.copyLocalSchemeSource(source)
        }
      } catch {
        response = FlutterError(
          code: "DIRECTORY_IMPORT_FAILED", message: error.localizedDescription, details: nil
        )
      }
      DispatchQueue.main.async {
        self.pendingDirectoryImport = nil
        self.pendingImportKind = nil
        result(response)
      }
    }
  }

  private static let localImportMaxBytes: Int64 = 512 * 1024 * 1024
  private static let localArchiveStagingMaxBytes: Int64 = 1024 * 1024 * 1024

  private static func isExcludedLocalImportEntry(_ name: String, topLevel: Bool) -> Bool {
    if topLevel && ["build", "sync", "log", "logs", "installation.yaml", "user.yaml", "__MACOSX"].contains(name) {
      return true
    }
    if name.hasPrefix(".") && name != ".nomedia" {
      return true
    }
    let lower = name.lowercased()
    return name == "__MACOSX"
      || lower == "system volume information"
      || lower == "$recycle.bin"
      || lower == "app-state.json"
      || name.hasSuffix(".userdb")
      || name.hasSuffix(".leveldb")
  }

  private static func copyFilteredDirectory(
    from source: URL,
    to destination: URL,
    manager: FileManager,
    copiedBytes: inout Int64,
    topLevel: Bool
  ) throws {
    try manager.createDirectory(at: destination, withIntermediateDirectories: false)
    let items = try manager.contentsOfDirectory(
      at: source,
      includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey],
      options: []
    )
    for item in items {
      let name = item.lastPathComponent
      if isExcludedLocalImportEntry(name, topLevel: topLevel) {
        continue
      }
      let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey])
      if values.isSymbolicLink == true {
        throw NSError(domain: "keytao/ios", code: 4, userInfo: [
          NSLocalizedDescriptionKey: "方案包不能包含符号链接：\(name)"
        ])
      }
      let target = destination.appendingPathComponent(name, isDirectory: values.isDirectory == true)
      if values.isDirectory == true {
        try copyFilteredDirectory(
          from: item,
          to: target,
          manager: manager,
          copiedBytes: &copiedBytes,
          topLevel: false
        )
      } else {
        let size = Int64(values.fileSize ?? 0)
        if size > localImportMaxBytes - copiedBytes {
          throw NSError(domain: "keytao/ios", code: 5, userInfo: [
            NSLocalizedDescriptionKey:
              "方案体积超过 512 MB 限制（在 \(name) 处超出）。请选择纯 Rime 文件夹或 ZIP、7z 方案压缩包（系统会自动过滤 build 目录）"
          ])
        }
        copiedBytes += size
        try manager.copyItem(at: item, to: target)
      }
    }
  }

  private static func copyLocalSchemeSource(_ source: URL) throws -> [String: String] {
    let scoped = source.startAccessingSecurityScopedResource()
    defer {
      if scoped { source.stopAccessingSecurityScopedResource() }
    }
    let isDirectory =
      (try? source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? source.hasDirectoryPath
    return isDirectory
      ? try copyLocalSchemeDirectory(source)
      : try copyLocalSchemeArchive(source)
  }

  private static func copyLocalSchemeDirectory(_ source: URL) throws -> [String: String] {
    let scoped = source.startAccessingSecurityScopedResource()
    defer {
      if scoped { source.stopAccessingSecurityScopedResource() }
    }
    let manager = FileManager.default
    let name = source.lastPathComponent
    guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
      try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
    else {
      throw NSError(domain: "keytao/ios", code: 3, userInfo: [
        NSLocalizedDescriptionKey: "无法读取所选目录"
      ])
    }
    let temporaryRoot = manager.temporaryDirectory
      .appendingPathComponent("local-scheme-\(UUID().uuidString)", isDirectory: true)
    let destination = temporaryRoot.appendingPathComponent(name, isDirectory: true)
    do {
      try manager.createDirectory(at: temporaryRoot, withIntermediateDirectories: false)
      var coordinationError: NSError?
      var copyError: Error?
      NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) {
        coordinatedSource in
        do {
          var copiedBytes: Int64 = 0
          try copyFilteredDirectory(
            from: coordinatedSource,
            to: destination,
            manager: manager,
            copiedBytes: &copiedBytes,
            topLevel: true
          )
        } catch {
          copyError = error
        }
      }
      if let error = coordinationError { throw error }
      if let error = copyError { throw error }
      return ["path": destination.path, "name": name, "temporaryDirectory": temporaryRoot.path]
    } catch {
      try? manager.removeItem(at: temporaryRoot)
      throw error
    }
  }

  private static func copyLocalSchemeArchive(_ source: URL) throws -> [String: String] {
    let scoped = source.startAccessingSecurityScopedResource()
    defer {
      if scoped { source.stopAccessingSecurityScopedResource() }
    }
    let manager = FileManager.default
    let fileName = source.lastPathComponent
    let values = try source.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
    guard !fileName.isEmpty, fileName != ".", fileName != "..", !fileName.contains("/"),
      values.isDirectory != true
    else {
      throw NSError(domain: "keytao/ios", code: 3, userInfo: [
        NSLocalizedDescriptionKey: "请选择纯 Rime 文件夹或 ZIP、7z 方案压缩包"
      ])
    }
    if let size = values.fileSize, Int64(size) > localArchiveStagingMaxBytes {
      throw NSError(domain: "keytao/ios", code: 5, userInfo: [
        NSLocalizedDescriptionKey:
          "方案压缩包过大（单包暂不支持超过 1 GB，解压过滤 build 目录后上限为 512 MB）。请选择纯 Rime 文件夹或 ZIP、7z 方案压缩包"
      ])
    }
    let temporaryRoot = manager.temporaryDirectory
      .appendingPathComponent("local-scheme-\(UUID().uuidString)", isDirectory: true)
    let destination = temporaryRoot.appendingPathComponent(fileName, isDirectory: false)
    do {
      try manager.createDirectory(at: temporaryRoot, withIntermediateDirectories: false)
      var coordinationError: NSError?
      var copyError: Error?
      NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) {
        coordinatedSource in
        do {
          try manager.copyItem(at: coordinatedSource, to: destination)
        } catch {
          copyError = error
        }
      }
      if let error = coordinationError { throw error }
      if let error = copyError { throw error }
      let displayName = ["zip", "7z"].contains(source.pathExtension.lowercased())
        ? source.deletingPathExtension().lastPathComponent
        : fileName
      return ["path": destination.path, "name": displayName, "temporaryDirectory": temporaryRoot.path]
    } catch {
      try? manager.removeItem(at: temporaryRoot)
      throw error
    }
  }

  private static func preparePaths() throws -> [String: String] {
    let manager = FileManager.default
    guard let appGroup = KeyTaoIOSAppGroup.resolve() else {
      let keyboard = Bundle.main.builtInPlugInsURL?.appendingPathComponent("KeyTaoKeyboard.appex")
      let hasKeyboard = keyboard.map { manager.fileExists(atPath: $0.path) } ?? false
      let groups = KeyTaoIOSAppGroup.mainSignedGroups ?? []
      let message: String
      if !hasKeyboard {
        message = "签名时移除了键盘扩展，请重新签名并保留键盘扩展。"
      } else if groups.isEmpty {
        message = "签名未包含 App Group，键盘无法与 App 共享方案。请使用带 App Group 的描述文件重新签名 App 和键盘扩展。"
      } else {
        message = "签名中的 App Group 不可用：\(groups.joined(separator: ", "))。请为 App 和键盘扩展签入同一个 App Group。"
      }
      throw NSError(domain: "keytao/ios", code: 1, userInfo: [
        NSLocalizedDescriptionKey: "\(message)（\(Bundle.main.bundleIdentifier ?? "")）"
      ])
    }
    let data = try manager.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
    ).appendingPathComponent("ink.rea.keytao-app", isDirectory: true)
    let cache = try manager.url(
      for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true
    ).appendingPathComponent("ink.rea.keytao-app", isDirectory: true)
    let userRoot = appGroup.userRoot
    for directory in [data, cache, userRoot] {
      try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    var noBackup = URLResourceValues()
    noBackup.isExcludedFromBackup = true
    var mutableUserRoot = userRoot
    try? mutableUserRoot.setResourceValues(noBackup)
    var habitsFile = userRoot.appendingPathComponent(".keytao-input-habits", isDirectory: false)
    if manager.fileExists(atPath: habitsFile.path) {
      try? habitsFile.setResourceValues(noBackup)
    }

    guard let resources = Bundle.main.resourceURL,
      let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
      let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
      !version.isEmpty, !build.isEmpty
    else {
      throw NSError(domain: "keytao/ios", code: 2, userInfo: [
        NSLocalizedDescriptionKey: "缺少应用版本信息"
      ])
    }
    let source = resources.appendingPathComponent("rime-data", isDirectory: true)
    guard manager.fileExists(atPath: source.appendingPathComponent("default.yaml").path) else {
      throw NSError(domain: "keytao/ios", code: 2, userInfo: [
        NSLocalizedDescriptionKey: "缺少内置 RIME 数据"
      ])
    }
    let stamp = "\(version)/\(build)"
    // The app and extension must derive the same deployment fingerprint.
    for root in [data, userRoot] {
      try KeyTaoIOSBundledData.refreshRimeData(
        from: source, to: root.appendingPathComponent("rime-data", isDirectory: true),
        bundleStamp: stamp
      )
    }
    try KeyTaoIOSBundledData.seedKeyboard(
      from: resources.appendingPathComponent("default-keyboard.yaml"), userRoot: userRoot
    )
    return ["dataDir": data.path, "cacheDir": cache.path, "userRoot": userRoot.path]
  }
}
