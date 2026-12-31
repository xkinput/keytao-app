import CryptoKit
import Darwin
import Foundation

/// Streams the iPhone handwriting model (`ppocrv6-tiny.kthw`) into a unique temporary file on
/// the App Group volume, verifies exact byte size + SHA-256 while streaming (never buffering the
/// file in memory), excludes both directory and file from iCloud/iTunes backup, and installs
/// atomically via `Darwin.rename`.
///
/// Contract safety guarantees:
/// - Zero POSIX file locks (`flock`/`fcntl`) on iOS (`0xdead10cc` safety).
/// - No cookies, no URL cache, no credential storage, `waitsForConnectivity = false`,
///   30 s data/read timeout (`timeoutIntervalForRequest = 30`), no short total wall-clock cap.
/// - Refuses mismatched `Content-Length` immediately before transferring the response body.
/// - Cleans leftover temp files older than 1 hour (`staleTempMaxAgeSeconds = 3600`) so
///   concurrent App and Keyboard downloads never disturb each other.
final class KeyTaoIOSHandwritingDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let dataTimeoutSeconds: TimeInterval = 30.0
    static let staleTempMaxAgeSeconds: TimeInterval = 3600.0

    struct Callbacks {
        let onProgress: (_ done: Int64, _ total: Int64) -> Void
        let onSuccess: (_ verifiedPath: String) -> Void
        let onFailure: (_ kind: KeyTaoHandwritingDownloadErrorKind) -> Void
    }

    private final class Flight {
        let info: KeyTaoHandwritingModelInfo
        let originalScheme: String
        let originalHost: String
        let originalPort: Int?
        let modelsDir: URL
        let tempDir: URL
        let tempFileURL: URL
        let finalFileURL: URL
        var session: URLSession?
        var task: URLSessionDataTask?
        var fileHandle: FileHandle?
        var hasher = SHA256()
        var bytesWritten: Int64 = 0
        var lastReportedBytes: Int64 = -1
        var rejectedReason: KeyTaoHandwritingDownloadErrorKind?
        var cancelled = false
        let callbacks: Callbacks

        init(
            info: KeyTaoHandwritingModelInfo,
            originalScheme: String,
            originalHost: String,
            originalPort: Int?,
            modelsDir: URL,
            tempDir: URL,
            tempFileURL: URL,
            finalFileURL: URL,
            callbacks: Callbacks
        ) {
            self.info = info
            self.originalScheme = originalScheme
            self.originalHost = originalHost
            self.originalPort = originalPort
            self.modelsDir = modelsDir
            self.tempDir = tempDir
            self.tempFileURL = tempFileURL
            self.finalFileURL = finalFileURL
            self.callbacks = callbacks
        }
    }

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(
        label: "ink.rea.keytao.ios.handwriting.downloader.io",
        qos: .utility
    )
    private var flight: Flight?
    private let sessionConfigurationFactory: () -> URLSessionConfiguration
    private let nowProvider: () -> Date

    init(
        sessionConfigurationFactory: @escaping () -> URLSessionConfiguration = KeyTaoIOSHandwritingDownloader.defaultConfiguration,
        nowProvider: @escaping () -> Date = Date.init
    ) {
        self.sessionConfigurationFactory = sessionConfigurationFactory
        self.nowProvider = nowProvider
        super.init()
    }

    deinit {
        invalidateAndCancel()
    }

    static func defaultConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = dataTimeoutSeconds
        config.timeoutIntervalForResource = 604_800 // 7 days (no short wall-clock total cap)
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return config
    }

    static func classifyError(_ error: Error) -> KeyTaoHandwritingDownloadErrorKind {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch URLError.Code(rawValue: nsError.code) {
            case .notConnectedToInternet,
                 .networkConnectionLost,
                 .timedOut,
                 .cannotFindHost,
                 .cannotConnectToHost,
                 .dnsLookupFailed,
                 .dataNotAllowed,
                 .internationalRoamingOff,
                 .callIsActive,
                 .secureConnectionFailed,
                 .cannotLoadFromNetwork:
                return .networkOrTimeout
            default:
                return .other
            }
        }
        return .other
    }

    /// Removes only leftover temporary files older than `maxAgeSeconds` (default 1 hour).
    static func cleanupStaleTempFiles(
        in tempDir: URL,
        now: Date = Date(),
        maxAgeSeconds: TimeInterval = staleTempMaxAgeSeconds
    ) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: tempDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsSubdirectoryDescendants]
        ) else {
            return
        }
        for url in entries {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate else {
                continue
            }
            if now.timeIntervalSince(modified) > maxAgeSeconds {
                try? fm.removeItem(at: url)
            }
        }
    }

    func start(
        info: KeyTaoHandwritingModelInfo,
        appGroupContainer: URL,
        modelsDir: URL,
        callbacks: Callbacks
    ) {
        guard let url = URL(string: info.url),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            DispatchQueue.main.async { callbacks.onFailure(.other) }
            return
        }

        let tempDir = appGroupContainer.appendingPathComponent("tmp-handwriting", isDirectory: true)
        let tempFileURL = tempDir.appendingPathComponent("\(UUID().uuidString).tmp", isDirectory: false)
        let finalFileURL = modelsDir.appendingPathComponent(info.fileName, isDirectory: false)

        let newFlight = Flight(
            info: info,
            originalScheme: scheme,
            originalHost: host,
            originalPort: url.port,
            modelsDir: modelsDir,
            tempDir: tempDir,
            tempFileURL: tempFileURL,
            finalFileURL: finalFileURL,
            callbacks: callbacks
        )

        lock.lock()
        let previous = flight
        flight = newFlight
        lock.unlock()

        if let previous {
            cancelFlight(previous)
        }

        // Perform all App Group directory creation, stale temp cleanup, and temp file creation
        // off the main thread on a serial I/O queue.
        let nowProvider = self.nowProvider
        let configFactory = self.sessionConfigurationFactory
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stillCurrent = (self.flight === newFlight) && !newFlight.cancelled
            self.lock.unlock()
            guard stillCurrent else { return }

            let fm = FileManager.default
            do {
                try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
                Self.excludeFromBackup(tempDir)
                try fm.createDirectory(at: modelsDir, withIntermediateDirectories: true)
                Self.excludeFromBackup(modelsDir)
            } catch {
                self.failFlightBeforeTask(newFlight, kind: .other)
                return
            }

            Self.cleanupStaleTempFiles(in: tempDir, now: nowProvider())

            guard fm.createFile(atPath: tempFileURL.path, contents: nil, attributes: nil),
                  let handle = try? FileHandle(forWritingTo: tempFileURL) else {
                try? fm.removeItem(at: tempFileURL)
                self.failFlightBeforeTask(newFlight, kind: .other)
                return
            }
            Self.excludeFromBackup(tempFileURL)

            var request = URLRequest(
                url: url,
                cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
                timeoutInterval: Self.dataTimeoutSeconds
            )
            request.httpMethod = "GET"
            request.httpShouldHandleCookies = false

            self.lock.lock()
            guard self.flight === newFlight, !newFlight.cancelled else {
                self.lock.unlock()
                try? handle.close()
                try? fm.removeItem(at: tempFileURL)
                return
            }
            // Per-flight URLSession invalidated on completion or cancel so delegate (self)
            // is never retained past the flight lifetime.
            let flightSession = URLSession(configuration: configFactory(), delegate: self, delegateQueue: nil)
            let task = flightSession.dataTask(with: request)
            newFlight.fileHandle = handle
            newFlight.session = flightSession
            newFlight.task = task
            self.lock.unlock()

            task.resume()
        }
    }

    private func failFlightBeforeTask(_ target: Flight, kind: KeyTaoHandwritingDownloadErrorKind) {
        lock.lock()
        let shouldNotify = (flight === target) && !target.cancelled
        if flight === target {
            flight = nil
        }
        lock.unlock()
        guard shouldNotify else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let cancelled = target.cancelled
            self.lock.unlock()
            if !cancelled {
                target.callbacks.onFailure(kind)
            }
        }
    }

    func cancel() {
        lock.lock()
        let current = flight
        flight = nil
        lock.unlock()
        if let current {
            cancelFlight(current)
        }
    }

    func invalidateAndCancel() {
        cancel()
    }

    private func cancelFlight(_ target: Flight) {
        lock.lock()
        target.cancelled = true
        let handle = target.fileHandle
        target.fileHandle = nil
        let task = target.task
        target.task = nil
        let flightSession = target.session
        target.session = nil
        lock.unlock()
        task?.cancel()
        flightSession?.invalidateAndCancel()
        let tempURL = target.tempFileURL
        ioQueue.async {
            try? handle?.close()
            try? FileManager.default.removeItem(at: tempURL)
        }
    }

    private static func excludeFromBackup(_ url: URL) {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutable.setResourceValues(values)
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        guard let current = flight, current.task === task, !current.cancelled else {
            lock.unlock()
            completionHandler(nil)
            return
        }
        let nextScheme = request.url?.scheme?.lowercased() ?? ""
        let nextHost = request.url?.host?.lowercased() ?? ""
        let nextPort = request.url?.port
        let sameHost = !nextHost.isEmpty && nextHost == current.originalHost
        let originalEffectivePort = Self.normalizedPort(scheme: current.originalScheme, port: current.originalPort)
        let nextEffectivePort = Self.normalizedPort(scheme: nextScheme, port: nextPort)
        let samePort = originalEffectivePort == nextEffectivePort
        let allowedScheme = (nextScheme == "https") || (nextScheme == "http" && current.originalScheme == "http")
        if !sameHost || !samePort || !allowedScheme {
            current.rejectedReason = .other
            lock.unlock()
            completionHandler(nil)
            task.cancel()
            return
        }
        lock.unlock()
        completionHandler(request)
    }

    private static func normalizedPort(scheme: String, port: Int?) -> Int? {
        guard let port else { return nil }
        if (scheme == "https" && port == 443) || (scheme == "http" && port == 80) {
            return nil
        }
        return port
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        guard let current = flight, current.task === dataTask, !current.cancelled else {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        let expectedSize = current.info.size
        let statusOK = (response as? HTTPURLResponse)?.statusCode == 200
        let contentLength = response.expectedContentLength
        let lengthMismatch = contentLength >= 0 && contentLength != expectedSize
        if !statusOK || lengthMismatch {
            current.rejectedReason = .other
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard let current = flight, current.task === dataTask, !current.cancelled,
              let handle = current.fileHandle else {
            lock.unlock()
            return
        }
        let nextTotal = current.bytesWritten + Int64(data.count)
        if nextTotal > current.info.size {
            current.rejectedReason = .other
            lock.unlock()
            dataTask.cancel()
            return
        }
        do {
            try handle.write(contentsOf: data)
        } catch {
            current.rejectedReason = .other
            lock.unlock()
            dataTask.cancel()
            return
        }
        current.hasher.update(data: data)
        current.bytesWritten = nextTotal
        let expected = current.info.size
        let shouldReport = (nextTotal == expected) || (nextTotal - current.lastReportedBytes >= 8_192)
        if shouldReport {
            current.lastReportedBytes = nextTotal
        }
        let callbacks = current.callbacks
        lock.unlock()

        if shouldReport {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let cancelled = current.cancelled
                self.lock.unlock()
                if !cancelled {
                    callbacks.onProgress(nextTotal, expected)
                }
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { session.finishTasksAndInvalidate() }
        lock.lock()
        guard let current = flight, current.task === task else {
            lock.unlock()
            return
        }
        flight = nil
        let wasCancelled = current.cancelled
        let rejected = current.rejectedReason
        let handle = current.fileHandle
        current.fileHandle = nil
        current.task = nil
        current.session = nil
        let bytesWritten = current.bytesWritten
        let digest = current.hasher.finalize()
        let info = current.info
        let tempURL = current.tempFileURL
        let finalURL = current.finalFileURL
        let modelsDir = current.modelsDir
        let callbacks = current.callbacks
        lock.unlock()

        try? handle?.close()

        if wasCancelled {
            try? FileManager.default.removeItem(at: tempURL)
            return
        }

        if let rejected {
            try? FileManager.default.removeItem(at: tempURL)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let cancelled = current.cancelled
                self.lock.unlock()
                if !cancelled {
                    callbacks.onFailure(rejected)
                }
            }
            return
        }

        if let error {
            try? FileManager.default.removeItem(at: tempURL)
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return
            }
            let kind = Self.classifyError(error)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let cancelled = current.cancelled
                self.lock.unlock()
                if !cancelled {
                    callbacks.onFailure(kind)
                }
            }
            return
        }

        // Verify exact byte size and SHA-256 before atomic rename.
        let digestHex = digest.map { String(format: "%02x", $0) }.joined()
        guard bytesWritten == info.size, digestHex == info.sha256.lowercased() else {
            try? FileManager.default.removeItem(at: tempURL)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let cancelled = current.cancelled
                self.lock.unlock()
                if !cancelled {
                    callbacks.onFailure(.other)
                }
            }
            return
        }

        Self.excludeFromBackup(modelsDir)
        Self.excludeFromBackup(tempURL)

        let renameResult = tempURL.path.withCString { src in
            finalURL.path.withCString { dst in
                Darwin.rename(src, dst)
            }
        }
        guard renameResult == 0 else {
            try? FileManager.default.removeItem(at: tempURL)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let cancelled = current.cancelled
                self.lock.unlock()
                if !cancelled {
                    callbacks.onFailure(.other)
                }
            }
            return
        }
        Self.excludeFromBackup(finalURL)

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let cancelled = current.cancelled
            self.lock.unlock()
            if !cancelled {
                callbacks.onProgress(bytesWritten, info.size)
                callbacks.onSuccess(finalURL.path)
            }
        }
    }
}
