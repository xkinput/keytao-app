import Cocoa
import InputMethodKit
import CKeytaoCore

switch CommandLine.arguments.dropFirst().first {
case "--check-accessibility":
  let status = AccessibilityPermissionHelper.Status.read()
  print("{\"trusted\":\(status.trusted),\"postEventAccess\":\(status.postEventAccess)}")
  exit(EXIT_SUCCESS)
case "--request-accessibility":
  AccessibilityPermissionHelper.requestAccess()
  exit(EXIT_SUCCESS)
default:
  break
}

if let subcommand = CommandLine.arguments.dropFirst().first,
  subcommand == "--deploy" || subcommand == "--reload" || subcommand == "--preview-candidates"
{
  if let sharedDir = bundledSharedDataDir() ?? resolveSharedDataDir() {
    setenv("KEYTAO_RIME_SHARED_DATA_DIR", sharedDir, 1)
  }
  if subcommand == "--preview-candidates" {
    keytao_run_preview_child_main()
  } else {
    _ = pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0)
    keytao_run_deploy_child_main()
  }
}

let installer = KeyTaoInputSourceInstaller()
let profile = resolveUserDataDir(home: FileManager.default.homeDirectoryForCurrentUser.path)
if CommandLine.arguments.count > 1 {
  switch CommandLine.arguments[1] {
  case "--register-input-source":
    installer.register()
    exit(0)
  case "--enable-input-source":
    guard let root = CommandLine.arguments.dropFirst(2).first else {
      installer.enablePrimary()
      exit(EXIT_SUCCESS)
    }
    guard installer.managesSystemProfile(root) else { exit(EXIT_SUCCESS) }
    guard inputEngineEnabled() else { exit(EXIT_FAILURE) }
    exit(installer.enablePrimary() ? EXIT_SUCCESS : EXIT_FAILURE)
  case "--stop-input-method":
    let root = CommandLine.arguments.dropFirst(2).first ?? profile
    guard installer.managesSystemProfile(root) else { exit(EXIT_SUCCESS) }
    exit(installer.stopInputMethod() ? EXIT_SUCCESS : EXIT_FAILURE)
  case "--select-input-source":
    installer.selectPrimary()
    exit(0)
  case "--disable-legacy-input-sources":
    installer.disableLegacySources()
    exit(0)
  case "--list-input-sources":
    installer.printKeyTaoSources()
    exit(0)
  case "--refresh-theme":
    _ = ImeThemeManager.shared.refreshInstalledTheme()
    exit(0)
  default:
    break
  }
}

guard inputEngineEnabled() else {
  if installer.managesSystemProfile(profile) {
    _ = installer.disableKeyTaoSources()
  }
  exit(EXIT_SUCCESS)
}

final class KeyTaoAppDelegate: NSObject, NSApplicationDelegate {
  private var imkServer: IMKServer?

  func applicationWillFinishLaunching(_ notification: Notification) {
    let bundleID = Bundle.main.bundleIdentifier ?? KeyTaoInputSource.bundleID
    let connectionName =
      Bundle.main.infoDictionary?["InputMethodConnectionName"] as? String
      ?? "\(bundleID)_Connection"
    let server = IMKServer(name: connectionName, bundleIdentifier: bundleID)
    if server == nil {
      NSLog("KeyTao: IMKServer returned nil — TIS may not have registered yet")
    }
    imkServer = server
    _ = AccessibilityPermissionHelper.shared
    _ = KeyTaoExecutableUpdateGuard.shared
    // Bring the shared runtime up before the first client connects, so librime
    // initialization never happens inside a synchronous IMKit callback.
    KeyTaoRuntime.shared.start()
    VoiceDictationCoordinator.configureRuntimeHooks(
      refreshEngineChoice: {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return KeyTaoVoiceEngineStore.shared.refresh(userDir: resolveUserDataDir(home: home))
      },
      openAppAction: { url in
        KeyTaoRuntime.openAppAction(url)
      }
    )
  }

  func applicationWillTerminate(_ notification: Notification) {
    KeyTaoInputController.prepareForShutdown()
  }
}

_ = pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
let app = NSApplication.shared
let appDelegate = KeyTaoAppDelegate()
app.delegate = appDelegate
app.setActivationPolicy(.accessory)
app.unhideWithoutActivation()
app.run()
