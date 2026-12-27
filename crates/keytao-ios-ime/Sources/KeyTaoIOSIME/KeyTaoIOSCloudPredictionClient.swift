import Foundation

struct AiTransformResult: Decodable {
    let result: String
    let mode: String
    let detectedLang: String?
    let targetLang: String?
    let style: String?
}

struct AiTransformFailure: LocalizedError {
    let message: String
    let code: String?
    let resetAt: String?
    var errorDescription: String? { message }

    init(message: String, code: String? = nil, resetAt: String? = nil) {
        self.message = message
        self.code = code
        self.resetAt = resetAt
    }

    var guidance: (message: String, action: String)? {
        switch code {
        case "AUTH_REQUIRED": ("请先在 KeyTao 应用中登录", "前往登录")
        case "UPGRADE_REQUIRED": ("当前版本过旧，请升级 KeyTao 应用", "前往更新")
        case "TRIAL_AVAILABLE": ("可免费开启 3 天体验", "开启 3 天试用")
        case "TRIAL_EXHAUSTED": ("体验用量已用完", "继续订阅使用")
        case "TRIAL_EXPIRED": ("3 天免费体验已结束", "继续订阅使用")
        case "SUBSCRIPTION_REQUIRED": ("AI 订阅未开通或已到期", "前往订阅")
        case "DAILY_QUOTA_EXCEEDED": ("今日 AI 额度已用完", "升级额度")
        case "MONTHLY_QUOTA_EXCEEDED": ("当前周期 AI 额度已用完", "升级额度")
        default: nil
        }
    }
}

final class KeyTaoIOSCloudPredictionClient: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = KeyTaoIOSCloudPredictionClient()

    private struct Auth: Decodable, Equatable {
        let auth_token: String
        let api_base: String
    }

    private struct Item: Codable {
        let text: String
        let kind: Kind
        let replace: String?
        let deleteChars: Int?
        let commitText: String?

        enum Kind: String, Codable {
            case word, phrase, sentence, emoji, correction
        }
    }

    private static let prepareTimeout: TimeInterval = 5
    private static let claimTimeout: TimeInterval = 3
    private static let deadlineMs = 4500
    private static let clientVersionHeader = "X-KeyTao-Client-Version"
    private static let clientVersion: String = {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let raw, !raw.isEmpty { return raw }
        return "3.0.4"
    }()

    private struct PrepareResponse: Decodable {
        let ready: Bool?
        let claimToken: String?
        let items: [Item]?
    }

    private struct Response: Decodable {
        let items: [Item]
    }

    private final class Flight {
        let task: URLSessionDataTask
        let finished = DispatchSemaphore(value: 0)
        var data = Data()
        var succeeded = false

        init(task: URLSessionDataTask) { self.task = task }
    }

    private let lock = NSLock()
    private var generation: UInt = 0
    private var authFile: URL?
    private var cachedAuth: (file: URL, modified: Date, inode: UInt64, auth: Auth)?
    private var session: URLSession?
    private var flight: Flight?
    private lazy var transformSession = makeSession(timeout: 12)

    @MainActor
    @discardableResult
    func transform(
        mode: String, text: String, targetLang: String?, style: String?, hasFullAccess: Bool,
        completion: @escaping @MainActor (Result<AiTransformResult, AiTransformFailure>) -> Void
    ) -> URLSessionDataTask? {
        guard hasFullAccess else {
            completion(.failure(AiTransformFailure(message: "请在系统设置中允许 KeyTao 完全访问")))
            return nil
        }
        guard text.unicodeScalars.count <= 500, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            completion(.failure(AiTransformFailure(message: "请输入 1–500 个字符")))
            return nil
        }
        let file = KeyTaoIOSAppGroup.resolve()?.predictionAuthFile
        lock.lock()
        let auth = readAuth(file: file)
        lock.unlock()
        guard let auth, !auth.auth_token.isEmpty else {
            completion(.failure(AiTransformFailure(message: "请先在 KeyTao 应用中登录", code: "AUTH_REQUIRED")))
            return nil
        }
        guard let url = endpoint("transform", auth: auth) else {
            completion(.failure(AiTransformFailure(message: "AI 服务地址无效")))
            return nil
        }

        var body = ["mode": mode, "text": text]
        body["targetLang"] = targetLang
        body["style"] = style
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.httpMethod = "POST"
        request.httpBody = try? JSONEncoder().encode(body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(auth.auth_token)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.clientVersion, forHTTPHeaderField: Self.clientVersionHeader)
        let task = transformSession.dataTask(with: request) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode
            let result: Result<AiTransformResult, AiTransformFailure>
            if error == nil, status == 200, let data, data.count <= 64 * 1024,
               let decoded = try? JSONDecoder().decode(AiTransformResult.self, from: data),
               decoded.mode == mode, !decoded.result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                result = .success(decoded)
            } else {
                struct ServerFailure: Decodable {
                    let error: String?
                    let code: String?
                    let resetAt: String?
                }
                let failure = data.flatMap {
                    $0.count <= 64 * 1024 ? try? JSONDecoder().decode(ServerFailure.self, from: $0) : nil
                }
                let message = switch status {
                case 401: "登录已失效，请在 KeyTao 应用中重新登录"
                case 403: "当前账号没有权限使用 AI 服务"
                case 422: "无法处理这段文本，请检查文本和选项"
                case 426: "当前客户端版本过旧，请升级至最新版 KeyTao App 后继续使用 AI 功能"
                case 429: "请求过于频繁，请稍后重试"
                default: "处理失败，请重试"
                }
                result = .failure(AiTransformFailure(
                    message: (status == 400 || status == 426) ? failure?.error ?? message : message,
                    code: status == 401 ? "AUTH_REQUIRED" : (status == 426 ? (failure?.code ?? "UPGRADE_REQUIRED") : failure?.code),
                    resetAt: failure?.resetAt
                ))
            }
            DispatchQueue.main.async { completion(result) }
        }
        task.resume()
        return task
    }

    private func endpoint(_ path: String, auth: Auth) -> URL? {
        guard let base = URL(string: auth.api_base), let host = base.host,
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil,
              base.scheme == "https" || (base.scheme == "http" && ["localhost", "127.0.0.1"].contains(host))
        else { return nil }
        return base.appendingPathComponent("api/ai/" + path)
    }

    // Called on the main thread before installing or clearing the C provider.
    func configure(authFile: URL?) -> UInt? {
        lock.lock()
        defer { lock.unlock() }
        guard self.authFile != authFile else { return nil }
        generation &+= 1
        self.authFile = authFile
        cachedAuth = nil
        session?.invalidateAndCancel()
        session = nil
        flight?.finished.signal()
        flight = nil
        return generation
    }

    func cancelInFlight(generation: UInt) {
        lock.lock()
        guard self.generation == generation, let pending = flight else {
            lock.unlock()
            return
        }
        flight = nil
        lock.unlock()
        pending.task.cancel()
        pending.finished.signal()
    }

    // The Rust prediction worker is the only caller that waits for networking.
    func predict(_ body: Data, generation: UInt) -> UnsafeMutablePointer<CChar>? {
        guard let (pending, auth) = start(
            path: "predict",
            body: body,
            headers: [
                "X-KeyTao-Predict-Protocol": "2",
                "X-KeyTao-Predict-Deadline-Ms": "\(Self.deadlineMs)",
                Self.clientVersionHeader: Self.clientVersion,
            ],
            generation: generation
        ) else { return nil }
        let completed = pending.finished.wait(timeout: .now() + Self.prepareTimeout) == .success
        lock.lock()
        let data: Data?
        if flight === pending {
            data = completed && pending.succeeded && readAuth(file: authFile) == auth ? pending.data : nil
            flight = nil
        } else {
            data = nil
        }
        lock.unlock()
        if !completed { pending.task.cancel() }
        guard let data, let prepared = try? JSONDecoder().decode(PrepareResponse.self, from: data) else {
            return nil
        }
        let items: [Item]
        if prepared.ready == true {
            guard let claimToken = prepared.claimToken, !claimToken.isEmpty,
                  let claimBody = try? JSONSerialization.data(withJSONObject: ["claimToken": claimToken]),
                  let (claimFlight, claimAuth) = start(
                      path: "predict",
                      body: claimBody,
                      headers: [
                          "X-KeyTao-Predict-Protocol": "2",
                          Self.clientVersionHeader: Self.clientVersion,
                      ],
                      generation: generation
                  ),
                  claimAuth == auth
            else { return nil }
            let claimCompleted = claimFlight.finished.wait(timeout: .now() + Self.claimTimeout) == .success
            lock.lock()
            let claimData: Data?
            if flight === claimFlight {
                claimData = claimCompleted && claimFlight.succeeded && readAuth(file: authFile) == auth
                    ? claimFlight.data : nil
                flight = nil
            } else {
                claimData = nil
            }
            lock.unlock()
            if !claimCompleted { claimFlight.task.cancel() }
            guard let claimData, let claimed = try? JSONDecoder().decode(Response.self, from: claimData) else {
                return nil
            }
            items = claimed.items
        } else if prepared.ready == false {
            return nil
        } else if let legacyItems = prepared.items {
            items = legacyItems
        } else {
            return nil
        }
        guard !items.isEmpty, let encoded = try? JSONEncoder().encode(items) else { return nil }
        return strdup(String(decoding: encoded, as: UTF8.self))
    }

    private func start(
        path: String,
        body: Data,
        headers: [String: String],
        generation: UInt
    ) -> (Flight, Auth)? {
        lock.lock()
        defer { lock.unlock() }
        guard generation == self.generation, flight == nil, let auth = readAuth(file: authFile), !auth.auth_token.isEmpty,
              let url = endpoint(path, auth: auth)
        else { return nil }

        let session = self.session ?? makeSession()
        self.session = session
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(auth.auth_token)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.clientVersion, forHTTPHeaderField: Self.clientVersionHeader)
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let pending = Flight(task: session.dataTask(with: request))
        flight = pending
        pending.task.resume()
        return (pending, auth)
    }

    private func readAuth(file authFile: URL?) -> Auth? {
        guard let authFile,
              let attributes = try? FileManager.default.attributesOfItem(atPath: authFile.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let modified = attributes[.modificationDate] as? Date,
              let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
              let size = (attributes[.size] as? NSNumber)?.intValue, size <= 8192
        else {
            cachedAuth = nil
            return nil
        }
        if let cachedAuth, cachedAuth.file == authFile, cachedAuth.modified == modified, cachedAuth.inode == inode {
            return cachedAuth.auth
        }
        cachedAuth = nil
        guard let data = try? Data(contentsOf: authFile),
              let auth = try? JSONDecoder().decode(Auth.self, from: data) else { return nil }
        cachedAuth = (authFile, modified, inode, auth)
        return auth
    }

    private func makeSession(timeout: TimeInterval = prepareTimeout) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let ok = (response as? HTTPURLResponse)?.statusCode == 200
            && response.expectedContentLength <= 64 * 1024
        completionHandler(ok ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard let flight, flight.task === dataTask else { return }
        guard data.count <= 64 * 1024 - flight.data.count else {
            dataTask.cancel()
            return
        }
        flight.data.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        defer { lock.unlock() }
        guard let flight, flight.task === task else { return }
        flight.succeeded = error == nil
        flight.finished.signal()
    }
}
