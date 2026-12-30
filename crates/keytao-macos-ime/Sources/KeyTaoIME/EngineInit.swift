import Cocoa
import InputMethodKit
import CKeytaoCore

private let appSharedDataDir = "/Applications/KeyTao.app/Contents/Resources/rime-data"

/// Prefer an explicit development override, otherwise use KeyTao's own profile.
func resolveUserDataDir(home: String) -> String {
    let environment = ProcessInfo.processInfo.environment
    if let override = environment["KEYTAO_RIME_USER_DATA_DIR"], hasKeyTaoSchema(at: override) {
        return override
    }

    return (home as NSString).appendingPathComponent("Library/keytao")
}

func inputEngineEnabled() -> Bool {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return resolveUserDataDir(home: home).withCString { keytao_engine_enabled_at($0) }
}

func hasKeyTaoSchema(at path: String) -> Bool {
    let fileManager = FileManager.default
    return fileManager.fileExists(atPath: (path as NSString).appendingPathComponent("keytao.schema.yaml")) ||
        fileManager.fileExists(atPath: (path as NSString).appendingPathComponent("build/keytao.schema.yaml"))
}

/// Finds the best shared rime-data directory available on this machine.
func resolveSharedDataDir() -> String? {
    let environment = ProcessInfo.processInfo.environment
    for key in ["KEYTAO_RIME_SHARED_DATA_DIR", "RIME_SHARED_DATA_DIR", "RIME_DATA_DIR"] {
        if let value = environment[key], hasDefaultYaml(at: value) {
            return value
        }
    }

    let candidates: [String?] = [
        appSharedDataDir,
        "/Applications/KeyTao.app/Contents/SharedSupport",
        bundledSharedDataDir(),
        "/Library/Input Methods/KeyTao.app/Contents/Resources/rime-data",
        "/Library/Input Methods/KeyTao.app/Contents/SharedSupport",
        "/Library/Input Methods/Squirrel.app/Contents/SharedSupport",
        "/opt/homebrew/share/rime-data",
        "/usr/local/share/rime-data",
    ]
    return candidates.compactMap { $0 }.first(where: hasDefaultYaml(at:))
}

func bundledSharedDataDir() -> String? {
    guard let resources = Bundle.main.resourceURL else { return nil }
    return ["rime-data", "SharedSupport"]
        .map { resources.appendingPathComponent($0).path }
        .first(where: hasDefaultYaml(at:))
}

private func hasDefaultYaml(at path: String) -> Bool {
    FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent("default.yaml"))
}

/// Path of the reload signal, as keytao-core spells it. The IME must not build
/// this path (or its signature) itself: the app writes the file through the
/// same shared implementation.
func reloadStampPath() -> String? {
    let userDir = resolveUserDataDir(home: FileManager.default.homeDirectoryForCurrentUser.path)
    guard let ptr = userDir.withCString({ keytao_reload_stamp_path_at($0) }) else {
        return nil
    }
    defer { keytao_free_string(ptr) }
    return String(cString: ptr)
}

/// Everything that happens once per input method process: bringing the shared
/// runtime up, declaring what this frontend can draw, and noticing when the app
/// has deployed new data.
///
/// None of it runs on the IMKit callback thread. `handleEvent:client:` is a
/// synchronous round trip from the client application, so a blocking
/// `keytao_init()` there would stall the foreground app's event loop, and a
/// stat of the reload stamp there would put file I/O on every keystroke.
final class KeyTaoRuntime {
    static let shared = KeyTaoRuntime()

    /// Posted on the main queue after the runtime became usable or reloaded.
    static let didReloadNotification = Notification.Name("ink.rea.keytao.runtimeDidReload")
    static let aiShortcutsDidChangeNotification = Notification.Name("ink.rea.keytao.aiShortcutsDidChange")
    static let stateDidChangeNotification = Notification.Name("ink.rea.keytao.runtimeStateDidChange")
    static let deploymentDidChangeNotification = Notification.Name("ink.rea.keytao.deploymentDidChange")

    private(set) var deploymentHint: String?
    private var missingSharedData = false

    /// How long to wait before retrying an initialization that failed, so a
    /// machine without deployed data does not rescan on every activation.
    private static let initializationRetryInterval: TimeInterval = 2
    /// How long to wait before looking for a user directory that does not exist yet.
    private static let watchRetryInterval: TimeInterval = 5

    private let queue = DispatchQueue(label: "ink.rea.keytao.runtime", qos: .utility)
    private let deploymentQueue = DispatchQueue(label: "ink.rea.keytao.deployment", qos: .utility)
    private let startLock = NSLock()
    private var started = false
    private static let maxSpareSessions = 2
    private let sessionPoolLock = NSLock()
    private var spareSessions: [(handle: UnsafeMutableRawPointer, generation: UInt64)] = []

    private var lastInitializationAttempt: Date?
    private var shutdownScheduled = false
    private var redeployRequestInProgress = false
    private var watchSource: DispatchSourceFileSystemObject?
    private var migrationWatchSource: DispatchSourceFileSystemObject?
    private var deploymentWatchSource: DispatchSourceFileSystemObject?
    /// Safety net for external `.keytao-redeploy` / `.keytao-action.json` writers.
    private var claimTimer: DispatchSourceTimer?
    /// Coalesces the claims requested after each key into one pending run. Main only.
    private var claimRequests: DispatchSourceUserDataOr?
    /// Runs only while the core has a hint or a deployment to track. Main only.
    private var hintTimer: DispatchSourceTimer?
    private var hintPolling = KeyTaoDeploymentHintPolling()

    private init() {}

    /// Safe to call from every controller: only the first call does work.
    func start() {
        startLock.lock()
        let alreadyStarted = started
        started = true
        startLock.unlock()
        guard !alreadyStarted else { return }

        keytao_set_state_callback({ _ in
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: KeyTaoRuntime.stateDidChangeNotification, object: nil)
            }
        }, nil)
        declareUiCapabilities()
        ImeThemeManager.shared.installThemeSources()

        let claims = DispatchSource.makeUserDataOrSource(queue: deploymentQueue)
        claims.setEventHandler { [weak self] in self?.pollRedeployRequest() }
        claims.resume()
        claimRequests = claims

        queue.async {
            self.refreshAiShortcuts()
            self.initializeIfNeeded()
            self.startWatchingReloadStamp()
        }
        deploymentQueue.async { [self] in
            self.startWatchingDeployment()
            let timer = DispatchSource.makeTimerSource(queue: self.deploymentQueue)
            timer.schedule(deadline: .now(), repeating: .seconds(5), leeway: .seconds(1))
            timer.setEventHandler { [weak self] in self?.pollRedeployRequest() }
            self.claimTimer = timer
            timer.resume()
        }
    }

    /// Called after the engine handled an event: in-process Lua writes its
    /// request files during that call. The file I/O runs on the deployment queue.
    func requestClaims() {
        claimRequests?.or(data: 1)
    }

    /// Ask for a retry without blocking the caller. Key handling uses this when
    /// there is still no session to talk to.
    func requestInitialization() {
        queue.async { self.initializeIfNeeded() }
    }

    func takeSession() -> UnsafeMutableRawPointer? {
        let generation = keytao_session_pool_generation()
        while let spare = removeSpareSession() {
            if spare.generation == generation {
                DispatchQueue.main.async { self.queue.async { self.fillSessionPool() } }
                return spare.handle
            }
            releaseSession(spare.handle)
        }
        return nil
    }

    func releaseSession(_ session: UnsafeMutableRawPointer) {
        queue.async { [address = UInt(bitPattern: session)] in
            keytao_destroy_session(UnsafeMutableRawPointer(bitPattern: address))
            self.fillSessionPool()
        }
    }

    private func removeSpareSession() -> (handle: UnsafeMutableRawPointer, generation: UInt64)? {
        sessionPoolLock.withLock {
            guard !spareSessions.isEmpty else { return nil }
            return spareSessions.removeLast()
        }
    }

    private func fillSessionPool() {
        guard !shutdownScheduled else { return }
        let generation = keytao_session_pool_generation()
        guard generation != UInt64.max else { return }
        let stale: [UnsafeMutableRawPointer] = sessionPoolLock.withLock {
            var dropped: [UnsafeMutableRawPointer] = []
            spareSessions.removeAll { entry in
                if entry.generation != generation {
                    dropped.append(entry.handle)
                    return true
                }
                return false
            }
            return dropped
        }
        for handle in stale { keytao_destroy_session(handle) }
        while sessionPoolLock.withLock({ spareSessions.count < Self.maxSpareSessions }) {
            guard let session = keytao_try_create_spare_session() else { return }
            guard generation == keytao_session_pool_generation() else {
                keytao_destroy_session(session)
                return
            }
            let kept = sessionPoolLock.withLock { () -> Bool in
                guard spareSessions.count < Self.maxSpareSessions else { return false }
                spareSessions.append((session, generation))
                return true
            }
            if !kept {
                keytao_destroy_session(session)
                return
            }
        }
    }

    /// Focus changes are a good moment to notice a deployment, and the check is
    /// cheap because it happens off the caller's thread.
    func checkForReload() {
        queue.async { self.consumeReloadRequest() }
    }

    /// Re-read resolved AI shortcuts off the IMKit callback thread (e.g. after
    /// an in-IME schema switch that did not write a reload stamp).
    func requestAiShortcutsRefresh() {
        queue.async { self.refreshAiShortcuts() }
    }

    func requestPrewarm() {
        queue.async {
            guard !self.stopIfDisabled() else { return }
            if keytao_prewarm() {
                self.fillSessionPool()
                self.postDidReload()
            }
        }
    }

    /// The input menu's explicit redeploy, which must reload even when the app
    /// wrote no stamp.
    func reloadNow(completion: @escaping (Bool) -> Void) {
        queue.async {
            guard !self.stopIfDisabled() else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let defaultUserDir = (home as NSString).appendingPathComponent("Library/keytao")
            guard resolveUserDataDir(home: home) == defaultUserDir else {
                NSLog("KeyTao: manual redeployment requires the default user data directory; custom profiles are unsupported")
                DispatchQueue.main.async { completion(false) }
                return
            }
            let deployed = keytao_run_deploy_child()
            var reloaded = false
            if deployed {
                if keytao_is_initialized() {
                    reloaded = keytao_reload()
                } else {
                    self.initializeEngine()
                    reloaded = keytao_is_initialized()
                }
            }
            if reloaded {
                self.refreshAiShortcuts()
                self.discardSpareSession()
                _ = keytao_prewarm()
                self.fillSessionPool()
                self.postDidReload()
            }
            let succeeded = reloaded
            DispatchQueue.main.async { completion(succeeded) }
        }
    }

    // MARK: - Private

    private func declareUiCapabilities() {
        // An IMKit panel draws its own colors, can stack candidates vertically,
        // tracks the mouse and casts a shadow. Without this the shared theme
        // layer assumes the soft-keyboard candidate bar shape.
        keytao_set_ui_capabilities(true, true, true, true, true, false)
    }

    private func initializeEngine() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let userDir = resolveUserDataDir(home: home)
        let sharedDir = resolveSharedDataDir()
        refreshSharedDataStatus()
        if keytao_init(userDir, sharedDir ?? "") {
            NSLog("KeyTao: engine initialized (user=%@, shared=%@)", userDir, sharedDir ?? "")
        } else {
            NSLog("KeyTao: engine initialization FAILED")
        }
    }

    private func refreshSharedDataStatus() {
        let missing = !hasDefaultYaml(at: appSharedDataDir) && bundledSharedDataDir() == nil
        DispatchQueue.main.async {
            guard self.missingSharedData != missing else { return }
            self.missingSharedData = missing
            if missing {
                NSLog("KeyTao: shared rime-data is missing; reinstall KeyTao.app in /Applications")
            }
            self.refreshDeploymentHint()
        }
    }

    private func initializeIfNeeded() {
        if stopIfDisabled() {
            return
        }
        if keytao_is_initialized() {
            fillSessionPool()
            return
        }
        if let last = lastInitializationAttempt,
           Date().timeIntervalSince(last) < Self.initializationRetryInterval {
            return
        }
        lastInitializationAttempt = Date()
        initializeEngine()
        if keytao_is_initialized() {
            refreshAiShortcuts()
            fillSessionPool()
            postDidReload()
        }
    }

    private func refreshAiShortcuts() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let userDir = resolveUserDataDir(home: home)
        let previousEngine = KeyTaoVoiceEngineStore.shared.current
        let nextEngine = KeyTaoVoiceEngineStore.shared.refresh(userDir: userDir)
        let engineChanged = previousEngine != nextEngine
        var shortcutsChanged = false
        if let ptr = userDir.withCString({ keytao_ai_shortcuts_json_at($0) }) {
            defer { keytao_free_string(ptr) }
            if let shortcuts = KeyTaoAiShortcuts.decode(json: String(cString: ptr)) {
                shortcutsChanged = KeyTaoAiShortcutsStore.shared.update(shortcuts)
            }
        }
        if shortcutsChanged || engineChanged {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.aiShortcutsDidChangeNotification, object: nil)
            }
        }
    }

    private func consumeReloadRequest() {
        guard !stopIfDisabled() else { return }
        guard keytao_is_initialized() else {
            refreshAiShortcuts()
            initializeIfNeeded()
            return
        }
        refreshSharedDataStatus()
        let reloaded = keytao_reload_if_stamp_changed()
        if reloaded {
            refreshAiShortcuts()
            discardSpareSession()
            _ = keytao_prewarm()
        }
        fillSessionPool()
        if reloaded { postDidReload() }
    }

    private func discardSpareSession() {
        while let spare = removeSpareSession() { keytao_destroy_session(spare.handle) }
    }

    private func stopIfDisabled() -> Bool {
        guard !inputEngineEnabled() else { return false }
        guard !shutdownScheduled else { return true }
        shutdownScheduled = true
        DispatchQueue.main.async {
            guard !inputEngineEnabled() else {
                self.resumeAfterCancelledShutdown()
                return
            }
            KeyTaoInputController.prepareForShutdown()
            self.queue.async {
                self.discardSpareSession()
                _ = keytao_reload()
                keytao_log_flush(200)
                DispatchQueue.main.async {
                    if inputEngineEnabled() {
                        KeyTaoInputController.resumeAfterCancelledShutdown()
                        self.resumeAfterCancelledShutdown()
                    } else {
                        NSApp.terminate(nil)
                    }
                }
            }
        }
        return true
    }

    private func resumeAfterCancelledShutdown() {
        queue.async {
            self.shutdownScheduled = false
            self.consumeReloadRequest()
            self.fillSessionPool()
        }
    }

    private func pollRedeployRequest() {
        pollLuaAction()
        guard !redeployRequestInProgress else { return }
        guard keytao_claim_redeploy_request() else { return }
        redeployRequestInProgress = true
        reloadNow { [weak self] succeeded in
            if !succeeded {
                NSLog("KeyTao: Lua-triggered runtime redeployment failed")
            }
            self?.deploymentQueue.async {
                self?.redeployRequestInProgress = false
            }
        }
    }

    private func pollLuaAction() {
        var buffer = [CChar](repeating: 0, count: 1024)
        guard keytao_claim_lua_action_url(&buffer, UInt(buffer.count)) else { return }
        let rawUrl = String(cString: buffer)
        guard let url = URL(string: rawUrl) else { return }
        DispatchQueue.main.async { Self.openAppAction(url) }
    }

    static func openAppAction(_ url: URL) {
        let workspace = NSWorkspace.shared
        let config = NSWorkspace.OpenConfiguration()
        config.activates = !["/quick-add", "/add-word", "/edit-code-order", "/insert-code-word"].contains(url.path)
        if let appURL = workspace.urlForApplication(withBundleIdentifier: "ink.rea.keytao-app")
            ?? (FileManager.default.fileExists(atPath: "/Applications/KeyTao.app")
                ? URL(fileURLWithPath: "/Applications/KeyTao.app")
                : nil)
        {
            workspace.open([url], withApplicationAt: appURL, configuration: config) { _, error in
                if let error {
                    let reason = error as NSError
                    NSLog("KeyTao: failed to open IME action (%@, %ld)", reason.domain, reason.code)
                    workspace.open(url, configuration: config, completionHandler: nil)
                }
            }
        } else {
            workspace.open(url, configuration: config, completionHandler: nil)
        }
    }

    func refreshDeploymentHint() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.refreshDeploymentHint() }
            return
        }
        let coreHint = keytao_deployment_hint().map { pointer in
            defer { keytao_free_string(pointer) }
            return String(cString: pointer)
        }
        // The missing-data hint is static and event-refreshed, so it never arms the timer.
        setHintPolling(hintPolling.needsRefresh(
            coreHint: coreHint,
            blocksInput: keytao_deployment_blocks_input(),
            now: ProcessInfo.processInfo.systemUptime
        ))
        let hint = coreHint ?? (missingSharedData ? "缺少键道输入法资源，请重新安装键道 App" : nil)
        guard deploymentHint != hint else { return }
        deploymentHint = hint
        NotificationCenter.default.post(name: Self.deploymentDidChangeNotification, object: nil)
    }

    /// Main only: the core just cleared its hint request, so no outcome will follow.
    func deploymentInputReset() {
        hintPolling.inputReset()
    }

    private func setHintPolling(_ active: Bool) {
        guard active != (hintTimer != nil) else { return }
        guard active else {
            hintTimer?.cancel()
            hintTimer = nil
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        timer.setEventHandler { [weak self] in self?.refreshDeploymentHint() }
        hintTimer = timer
        timer.resume()
    }

    private func startWatchingDeployment() {
        deploymentWatchSource?.cancel()
        deploymentWatchSource = nil
        guard let stampPath = reloadStampPath() else { return }
        let root = (stampPath as NSString).deletingLastPathComponent
        let build = (root as NSString).appendingPathComponent("build")
        let watchedPath = FileManager.default.fileExists(atPath: build) ? build : root
        let descriptor = open(watchedPath, O_EVTONLY)
        guard descriptor >= 0 else {
            deploymentQueue.asyncAfter(deadline: .now() + Self.watchRetryInterval) { [weak self] in
                self?.startWatchingDeployment()
            }
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .delete, .rename, .revoke],
            queue: deploymentQueue
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.refreshDeploymentHint()
            self.startWatchingDeployment()
        }
        source.setCancelHandler { close(descriptor) }
        deploymentWatchSource = source
        source.resume()
        // The 250 ms claim guard used to refresh the core's cached deploy flag;
        // deploy start/end writes in this directory now drive it instead.
        // ponytail: a crashed deployer leaves it stale until the next event or focus prewarm.
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        _ = resolveUserDataDir(home: home).withCString { keytao_deployment_in_progress_at($0) }
        refreshDeploymentHint()
    }

    private func startWatchingReloadStamp() {
        watchSource?.cancel()
        watchSource = nil

        guard let stampPath = reloadStampPath() else {
            return
        }
        // Watch the stamp itself once it exists: the app rewrites it in place,
        // which leaves the directory entry untouched and would never reach a
        // watcher on the directory. Before the first deployment the file is
        // missing, so the directory is watched until it shows up.
        let stampExists = FileManager.default.fileExists(atPath: stampPath)
        let watchedPath = stampExists
            ? stampPath
            : (stampPath as NSString).deletingLastPathComponent
        let descriptor = open(watchedPath, O_EVTONLY)
        guard descriptor >= 0 else {
            queue.asyncAfter(deadline: .now() + Self.watchRetryInterval) { [weak self] in
                self?.startWatchingReloadStamp()
            }
            return
        }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .extend, .delete, .rename, .revoke],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.consumeReloadRequest()
            // The stamp may have just been created, replaced by a rename, or
            // unlinked, so the watch is rebuilt against whatever is there now.
            self.startWatchingReloadStamp()
        }
        source.setCancelHandler {
            close(descriptor)
        }
        watchSource = source
        source.resume()

        startWatchingMigrationDirectory(stampPath: stampPath)
        consumeReloadRequest()
    }

    private func startWatchingMigrationDirectory(stampPath: String) {
        migrationWatchSource?.cancel()
        migrationWatchSource = nil
        // Migration commits its marker in runtime/ after publishing the stamp.
        let root = (stampPath as NSString).deletingLastPathComponent
        let runtime = (root as NSString).appendingPathComponent("runtime")
        let descriptor = open(runtime, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .delete, .rename, .revoke],
            queue: queue
        )
        source.setEventHandler { [weak self] in
            self?.consumeReloadRequest()
        }
        source.setCancelHandler { close(descriptor) }
        migrationWatchSource = source
        source.resume()
    }

    private func postDidReload() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didReloadNotification, object: nil)
        }
    }
}
