import Cocoa
import ApplicationServices

private final class DraggableAppTileView: NSView, NSDraggingSource {
    private let appURL: URL
    private let revealButton: NSButton
    private var dragStartPoint: NSPoint?
    var onRevealInFinder: (() -> Void)?

    override var mouseDownCanMoveWindow: Bool { false }

    init(appURL: URL, onRevealInFinder: @escaping () -> Void) {
        self.appURL = appURL
        self.onRevealInFinder = onRevealInFinder
        self.revealButton = NSButton(title: "在访达中显示", target: nil, action: nil)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        updateChromeColors()

        let iconImage = NSWorkspace.shared.icon(forFile: appURL.path)
        iconImage.size = NSSize(width: 34, height: 34)
        let iconView = NSImageView(image: iconImage)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 34),
            iconView.heightAnchor.constraint(equalToConstant: 34),
        ])

        let nameLabel = NSTextField(labelWithString: "KeyTao 输入法（按住此处拖动到权限列表，仅需授权此项）")
        nameLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingTail

        let pathLabel = NSTextField(labelWithString: appURL.path)
        pathLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        pathLabel.textColor = .secondaryLabelColor
        pathLabel.lineBreakMode = .byTruncatingMiddle

        let textStack = NSStackView(views: [nameLabel, pathLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        revealButton.target = self
        revealButton.action = #selector(handleRevealClicked)
        revealButton.bezelStyle = .rounded
        revealButton.controlSize = .small
        revealButton.setContentHuggingPriority(.required, for: .horizontal)

        var arranged: [NSView] = []
        if let grip = NSImage(
            systemSymbolName: "line.3.horizontal",
            accessibilityDescription: "拖动应用"
        ) {
            let gripView = NSImageView(image: grip)
            gripView.contentTintColor = .tertiaryLabelColor
            gripView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                gripView.widthAnchor.constraint(equalToConstant: 14),
                gripView.heightAnchor.constraint(equalToConstant: 14),
            ])
            arranged.append(gripView)
        }
        arranged.append(contentsOf: [iconView, textStack, revealButton])

        let row = NSStackView(views: arranged)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)

        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateChromeColors()
    }

    private func updateChromeColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.45).cgColor
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.6).cgColor
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        let buttonPoint = revealButton.convert(event.locationInWindow, from: nil)
        if revealButton.bounds.contains(buttonPoint) {
            super.mouseDown(with: event)
            return
        }
        dragStartPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseUp(with event: NSEvent) {
        dragStartPoint = nil
        super.mouseUp(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStartPoint else { return }
        let current = convert(event.locationInWindow, from: nil)
        if hypot(current.x - start.x, current.y - start.y) < 3 {
            return
        }
        dragStartPoint = nil

        let draggingItem = NSDraggingItem(pasteboardWriter: appURL as NSURL)
        let dragSize = NSSize(width: 48, height: 48)
        let dragIcon = NSWorkspace.shared.icon(forFile: appURL.path)
        dragIcon.size = dragSize
        let dragOrigin = NSPoint(x: current.x - dragSize.width / 2, y: current.y - dragSize.height / 2)
        draggingItem.setDraggingFrame(NSRect(origin: dragOrigin, size: dragSize), contents: dragIcon)
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        [.copy, .generic]
    }

    @objc private func handleRevealClicked() {
        onRevealInFinder?()
    }
}

final class AccessibilityPermissionHelper: NSObject, NSWindowDelegate {
    static let shared = AccessibilityPermissionHelper()
    private static let permissionRequested = Notification.Name("ink.rea.inputmethod.keytao.accessibility-requested")
    private static let permissionRequestFromApp = Notification.Name("ink.rea.inputmethod.keytao.accessibility-request")
    private static let permissionRefreshFromApp = Notification.Name("ink.rea.inputmethod.keytao.accessibility-refresh")
    private static let fallbackImeBundleURL = URL(fileURLWithPath: "/Library/Input Methods/KeyTao.app")

    struct Status: Codable, Equatable {
        let trusted: Bool
        let postEventAccess: Bool

        static func read() -> Self {
            Self(trusted: AXIsProcessTrusted(), postEventAccess: CGPreflightPostEventAccess())
        }
    }

    private struct Snapshot: Encodable {
        let pid: Int32
        let trusted: Bool
        let postEventAccess: Bool
        let updatedAt: Int64
    }

    private let hadPostEventAccessAtLaunch: Bool
    private var lastStatus: Status
    private var timer: Timer?
    private var panel: NSPanel?
    private var panelMessage: NSTextField?
    private var statusPillBackground: NSView?
    private var statusPillLabel: NSTextField?
    private var authorizeButton: NSButton?
    private var checkButton: NSButton?
    private var restartButton: NSButton?
    private var promptAfter = Date.distantPast
    private var restartScheduled = false

    private static let checkTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private var imeBundleURL: URL {
        let current = Bundle.main.bundleURL
        if current.pathExtension == "app" && FileManager.default.fileExists(atPath: current.path) {
            return current
        }
        return Self.fallbackImeBundleURL
    }

    private override init() {
        let status = Status.read()
        hadPostEventAccessAtLaunch = status.postEventAccess
        lastStatus = status
        super.init()
        writeSnapshot(status)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(permissionChanged(_:)),
            name: Notification.Name("com.apple.accessibility.api"), object: nil,
            suspensionBehavior: .deliverImmediately
        )
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(permissionRequested(_:)),
            name: Self.permissionRequested, object: nil, suspensionBehavior: .deliverImmediately
        )
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(handleAppRequest(_:)),
            name: Self.permissionRequestFromApp, object: nil, suspensionBehavior: .deliverImmediately
        )
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(handleAppRefresh(_:)),
            name: Self.permissionRefreshFromApp, object: nil, suspensionBehavior: .deliverImmediately
        )
    }

    static func requestAccess() {
        DistributedNotificationCenter.default().postNotificationName(
            permissionRequested, object: nil, userInfo: nil, deliverImmediately: true
        )
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        _ = CGRequestPostEventAccess()
    }

    func correctionNeedsAccess() {
        DispatchQueue.main.async {
            if self.refreshStatus(correctionTriggered: true) == .prompt {
                self.presentPermissionPrompt()
            }
        }
    }

    @objc private func permissionChanged(_ notification: Notification) {
        DispatchQueue.main.async { self.refreshStatus(forceWriteSnapshot: true) }
    }

    @objc private func permissionRequested(_ notification: Notification) {
        DispatchQueue.main.async {
            if self.refreshStatus() == .prompt { self.startWatchingForGrant() }
        }
    }

    @objc private func handleAppRequest(_ notification: Notification) {
        DispatchQueue.main.async {
            self.startWatchingForGrant()
            let current = Status.read()
            if !current.postEventAccess {
                self.presentPermissionPrompt(force: true)
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
                _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
                _ = CGRequestPostEventAccess()
                DispatchQueue.main.async {
                    self.refreshStatus(forceWriteSnapshot: true)
                }
            }
        }
    }

    @objc private func handleAppRefresh(_ notification: Notification) {
        DispatchQueue.main.async { self.refreshStatus(forceWriteSnapshot: true) }
    }

    @discardableResult
    private func refreshStatus(
        correctionTriggered: Bool = false,
        forceWriteSnapshot: Bool = false,
        manualCheck: Bool = false
    ) -> AccessibilityGrantDecision {
        let status = Status.read()
        let decision = AccessibilityGrantDecision(
            hadPostEventAccessAtLaunch: hadPostEventAccessAtLaunch,
            wasTrusted: lastStatus.trusted, trusted: status.trusted,
            postEventAccess: status.postEventAccess, correctionTriggered: correctionTriggered
        )
        if forceWriteSnapshot || status != lastStatus {
            writeSnapshot(status)
            lastStatus = status
        }
        updatePanelForStatus(status, manualCheck: manualCheck)
        if status.trusted && status.postEventAccess {
            timer?.invalidate()
            timer = nil
            if panel != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                    self?.dismissPrompt()
                }
            }
            return decision
        }
        if (decision == .restart || (manualCheck && status.trusted && !status.postEventAccess)) && !restartScheduled {
            scheduleRestart()
        }
        return decision
    }

    private func scheduleRestart() {
        guard !restartScheduled else { return }
        restartScheduled = true
        timer?.invalidate()
        timer = nil
        panelMessage?.stringValue = "已检测到辅助功能授权，正在重启 KeyTao 输入法进程以立即生效…"
        updateStatusBadge(text: "已授权 · 正在重启", color: .systemBlue)
        restartButton?.isEnabled = false
        checkButton?.isEnabled = false
        authorizeButton?.isEnabled = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.dismissPrompt()
            self?.restartWhenIdle()
        }
    }

    private func writeSnapshot(_ status: Status) {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/keytao/.keytao-ime-accessibility.json")
        let snapshot = Snapshot(
            pid: getpid(), trusted: status.trusted, postEventAccess: status.postEventAccess,
            updatedAt: Int64(Date().timeIntervalSince1970)
        )
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
        } catch {
            NSLog("KeyTao: could not write Accessibility status: %@", error.localizedDescription)
        }
    }

    private func spawnDetachedRelaunch() {
        let bundlePath = imeBundleURL.path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 0.35; /usr/bin/open -g \"$1\" >/dev/null 2>&1", "_", bundlePath]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    private func restartWhenIdle() {
        guard KeyTaoInputController.canTerminateForRelaunch else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.restartWhenIdle() }
            return
        }
        KeyTaoInputController.prepareForShutdown()
        spawnDetachedRelaunch()
        NSLog("KeyTao: Accessibility permission granted or manual restart requested; exiting for relaunch")
        NSApp.terminate(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            exit(0)
        }
    }

    private func startWatchingForGrant() {
        timer?.invalidate()
        let deadline = ProcessInfo.processInfo.systemUptime + 300
        let watch = Timer(timeInterval: 0.8, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            self.refreshStatus()
            if ProcessInfo.processInfo.systemUptime >= deadline {
                timer.invalidate()
                self.timer = nil
            }
        }
        timer = watch
        RunLoop.main.add(watch, forMode: .common)
    }

    private func updateStatusBadge(text: String, color: NSColor) {
        statusPillLabel?.stringValue = text
        statusPillLabel?.textColor = color
        statusPillBackground?.layer?.backgroundColor = color.withAlphaComponent(0.16).cgColor
        statusPillBackground?.layer?.borderColor = color.withAlphaComponent(0.42).cgColor
    }

    private func updatePanelForStatus(_ status: Status, manualCheck: Bool = false) {
        guard panel != nil else { return }
        let checkedAt = Self.checkTimeFormatter.string(from: Date())
        if status.trusted && status.postEventAccess {
            updateStatusBadge(text: "已生效", color: .systemGreen)
            panelMessage?.stringValue = "辅助功能权限已生效（\(checkedAt) 已确认），Tab 一键纠错可正常使用。"
            authorizeButton?.keyEquivalent = ""
            restartButton?.keyEquivalent = ""
            restartButton?.bezelColor = nil
        } else if status.trusted {
            updateStatusBadge(text: "已授权 · 需重启输入法", color: .systemBlue)
            panelMessage?.stringValue = "已检测到系统授权（\(checkedAt)）！需要重启 KeyTao 输入法进程以加载最新权限，请点击「重启输入法」。"
            authorizeButton?.keyEquivalent = ""
            restartButton?.keyEquivalent = "\r"
            restartButton?.bezelColor = .controlAccentColor
        } else {
            updateStatusBadge(text: "未授权", color: .systemOrange)
            if manualCheck {
                panelMessage?.stringValue = "\(checkedAt) 已检查：系统仍返回未授权。若列表（macOS 27 为「设备控制与数据访问」）中已有旧的 KeyTao 且开关已打开，请先选中旧条目点「−」移除，再把上方灰色星星图标的 KeyTao 拖入列表并勾选，然后点击「检查状态」或「重启输入法」。"
            } else {
                panelMessage?.stringValue = "在浏览器、Electron 等应用中使用 Tab 一键纠错需要系统「辅助功能」（macOS 27 为「设备控制与数据访问」）权限。只需授权上方灰色星星图标的 KeyTao 输入法（无需授权主 App）；点击「前往授权」后可直接把上方卡片拖入列表并勾选，授权后重启输入法进程即可生效。"
            }
            restartButton?.keyEquivalent = ""
            restartButton?.bezelColor = nil
            authorizeButton?.keyEquivalent = "\r"
        }
    }

    private func presentPermissionPrompt(force: Bool = false) {
        if let existing = panel {
            updatePanelForStatus(Status.read())
            if NSApp.isHidden { NSApp.unhideWithoutActivation() }
            existing.orderFrontRegardless()
            return
        }
        guard force || Date() >= promptAfter else { return }

        let width: CGFloat = 520
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 310),
            styleMask: [.titled, .closable, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isFloatingPanel = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.delegate = self

        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        panel.contentView = effect

        let title = NSTextField(labelWithString: "需要「辅助功能」权限以支持一键纠错")
        title.font = .systemFont(ofSize: 15.5, weight: .semibold)
        title.textColor = .labelColor

        let pill = NSView()
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 10
        pill.layer?.borderWidth = 1
        pill.translatesAutoresizingMaskIntoConstraints = false

        let pillLabel = NSTextField(labelWithString: "未授权")
        pillLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        pillLabel.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(pillLabel)
        NSLayoutConstraint.activate([
            pillLabel.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 9),
            pillLabel.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -9),
            pillLabel.topAnchor.constraint(equalTo: pill.topAnchor, constant: 3),
            pillLabel.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -3),
        ])
        pill.setContentHuggingPriority(.required, for: .horizontal)

        let titleGroup = NSStackView()
        titleGroup.orientation = .horizontal
        titleGroup.alignment = .centerY
        titleGroup.spacing = 10
        if let icon = NSApp.applicationIconImage {
            let image = NSImageView(image: icon)
            image.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                image.widthAnchor.constraint(equalToConstant: 26),
                image.heightAnchor.constraint(equalToConstant: 26),
            ])
            titleGroup.addArrangedSubview(image)
        }
        titleGroup.addArrangedSubview(title)

        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [titleGroup, headerSpacer, pill])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8

        let bundleURL = imeBundleURL
        let dragTile = DraggableAppTileView(appURL: bundleURL) {
            NSWorkspace.shared.activateFileViewerSelecting([bundleURL])
        }
        dragTile.translatesAutoresizingMaskIntoConstraints = false

        let message = NSTextField(wrappingLabelWithString: "")
        message.font = .systemFont(ofSize: 12.5)
        message.textColor = .secondaryLabelColor
        message.maximumNumberOfLines = 0

        let later = NSButton(title: "暂不授权", target: self, action: #selector(dismissPrompt))
        let check = NSButton(title: "检查状态", target: self, action: #selector(checkPermissionManually))
        let restart = NSButton(title: "重启输入法", target: self, action: #selector(restartFromPanel))
        let authorize = NSButton(title: "前往授权", target: self, action: #selector(authorizeFromPanel))
        later.bezelStyle = .rounded
        check.bezelStyle = .rounded
        restart.bezelStyle = .rounded
        authorize.bezelStyle = .rounded

        let buttonSpacer = NSView()
        buttonSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [later, buttonSpacer, check, restart, authorize])
        buttons.orientation = .horizontal
        buttons.alignment = .centerY
        buttons.spacing = 8

        let content = NSStackView(views: [header, dragTile, message, buttons])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 14
        content.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(content)

        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 22),
            content.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -22),
            content.topAnchor.constraint(equalTo: effect.topAnchor, constant: 34),
            content.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -20),
            header.widthAnchor.constraint(equalTo: content.widthAnchor),
            dragTile.widthAnchor.constraint(equalTo: content.widthAnchor),
            message.widthAnchor.constraint(equalTo: content.widthAnchor),
            buttons.widthAnchor.constraint(equalTo: content.widthAnchor),
        ])

        self.panel = panel
        self.panelMessage = message
        self.statusPillBackground = pill
        self.statusPillLabel = pillLabel
        self.authorizeButton = authorize
        self.checkButton = check
        self.restartButton = restart

        updatePanelForStatus(Status.read())
        effect.layoutSubtreeIfNeeded()
        let fittingHeight = max(270, effect.fittingSize.height)
        panel.setContentSize(NSSize(width: width, height: fittingHeight))

        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: frame.midX - width / 2, y: frame.midY - panel.frame.height / 2))
        } else {
            panel.center()
        }

        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        panel.orderFrontRegardless()
    }

    @objc private func authorizeFromPanel() {
        panelMessage?.stringValue = "已打开系统设置「辅助功能」：请将上方 KeyTao 拖入列表并开启开关（若旧条目已开启仍无效，请先点「−」移除再拖入），随后点击「检查状态」或「重启输入法」。"
        startWatchingForGrant()
        DispatchQueue.global(qos: .userInitiated).async {
            Self.requestAccess()
            DispatchQueue.main.async {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                    NSWorkspace.shared.open(url)
                }
                self.refreshStatus(forceWriteSnapshot: true)
            }
        }
    }

    @objc private func checkPermissionManually() {
        startWatchingForGrant()
        _ = refreshStatus(correctionTriggered: true, forceWriteSnapshot: true, manualCheck: true)
    }

    @objc private func restartFromPanel() {
        guard !restartScheduled else { return }
        restartScheduled = true
        timer?.invalidate()
        timer = nil
        panelMessage?.stringValue = "正在重启 KeyTao 输入法进程以加载最新权限…"
        updateStatusBadge(text: "正在重启", color: .systemBlue)
        restartButton?.isEnabled = false
        checkButton?.isEnabled = false
        authorizeButton?.isEnabled = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.dismissPrompt()
            self?.restartWhenIdle()
        }
    }

    @objc private func dismissPrompt() {
        panel?.orderOut(nil)
        clearPanelReferences()
        promptAfter = Date().addingTimeInterval(30)
    }

    func windowWillClose(_ notification: Notification) {
        clearPanelReferences()
        promptAfter = Date().addingTimeInterval(30)
    }

    private func clearPanelReferences() {
        panel?.delegate = nil
        panel = nil
        panelMessage = nil
        statusPillBackground = nil
        statusPillLabel = nil
        authorizeButton = nil
        checkButton = nil
        restartButton = nil
    }
}
