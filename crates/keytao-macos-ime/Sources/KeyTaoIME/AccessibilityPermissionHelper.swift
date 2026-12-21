import Cocoa
import ApplicationServices

final class AccessibilityPermissionHelper: NSObject {
    static let shared = AccessibilityPermissionHelper()
    private static let permissionRequested = Notification.Name("ink.rea.inputmethod.keytao.accessibility-requested")
    private static let permissionRequestFromApp = Notification.Name("ink.rea.inputmethod.keytao.accessibility-request")
    private static let permissionRefreshFromApp = Notification.Name("ink.rea.inputmethod.keytao.accessibility-refresh")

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
    private var promptAfter = Date.distantPast
    private var restartScheduled = false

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
        forceWriteSnapshot: Bool = false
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
        if decision == .restart && !restartScheduled {
            restartScheduled = true
            dismissPrompt()
            timer?.invalidate()
            timer = nil
            restartWhenIdle()
        }
        return decision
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

    private func restartWhenIdle() {
        guard KeyTaoInputController.canTerminateForRelaunch else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.restartWhenIdle() }
            return
        }
        KeyTaoInputController.prepareForShutdown()
        NSLog("KeyTao: Accessibility permission granted; exiting for relaunch")
        NSApp.terminate(nil)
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

    private func presentPermissionPrompt() {
        guard panel == nil, Date() >= promptAfter else { return }
        let width: CGFloat = 450
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 200),
            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        let effect = NSVisualEffectView()
        effect.material = .hudWindow
        effect.state = .active
        panel.contentView = effect

        let title = NSTextField(labelWithString: "需要「辅助功能」权限以支持一键纠错")
        title.font = .systemFont(ofSize: 16, weight: .semibold)
        let header = NSStackView()
        header.spacing = 10
        if let icon = NSApp.applicationIconImage {
            let image = NSImageView(image: icon)
            image.widthAnchor.constraint(equalToConstant: 28).isActive = true
            image.heightAnchor.constraint(equalTo: image.widthAnchor).isActive = true
            header.addArrangedSubview(image)
        }
        header.addArrangedSubview(title)

        let message = NSTextField(wrappingLabelWithString:
            "在浏览器、Electron 等应用中使用 Tab 一键修正错别字时，KeyTao 需要系统「辅助功能」权限。在系统设置中勾选 KeyTao 后，输入法将自动重启并立即生效。"
        )
        message.font = .systemFont(ofSize: 13)
        let later = NSButton(title: "暂不授权", target: self, action: #selector(dismissPrompt))
        let authorize = NSButton(title: "前往授权", target: self, action: #selector(authorizeFromPanel))
        let buttons = NSStackView(views: [later, authorize])
        buttons.spacing = 8
        let content = NSStackView(views: [header, message, buttons])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 12
        content.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 22),
            content.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -22),
            content.centerYAnchor.constraint(equalTo: effect.centerYAnchor),
            message.widthAnchor.constraint(equalTo: content.widthAnchor),
        ])
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: frame.midX - width / 2, y: frame.midY - panel.frame.height / 2))
        } else {
            panel.center()
        }
        self.panel = panel
        panelMessage = message
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        panel.orderFrontRegardless()
    }

    @objc private func authorizeFromPanel() {
        panelMessage?.stringValue = "正在等待系统授权… 授权后将自动重启输入法"
        startWatchingForGrant()
        DispatchQueue.global(qos: .userInitiated).async {
            Self.requestAccess()
            DispatchQueue.main.async {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                    NSWorkspace.shared.open(url)
                }
                self.refreshStatus()
            }
        }
    }

    @objc private func dismissPrompt() {
        panel?.orderOut(nil)
        panel = nil
        panelMessage = nil
        promptAfter = Date().addingTimeInterval(30)
    }
}
