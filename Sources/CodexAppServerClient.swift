import Foundation
import Darwin

enum CodexAppServerError: LocalizedError {
    case runtimeNotFound
    case processUnavailable
    case malformedResponse
    case serverError(String)
    case missingResult
    case requestTimedOut
    case responseTooLarge

    var errorDescription: String? {
        switch self {
        case .runtimeNotFound:
            return "未找到客户端内置的 Codex 程序，请确认 ChatGPT / Codex 已安装在 /Applications。"
        case .processUnavailable:
            return "Codex app-server is not running."
        case .malformedResponse:
            return "Codex app-server returned an unexpected response."
        case .serverError(let message):
            return message
        case .missingResult:
            return "Codex app-server response did not include a result."
        case .requestTimedOut:
            return "Codex app-server 请求超时。"
        case .responseTooLarge:
            return "Codex app-server 响应超过大小限制。"
        }
    }
}

/// Bound each newline-delimited frame, not the total size of a batch of frames.
struct AppServerLineBuffer {
    static let maximumFrameBytes = 16 * 1024 * 1024
    let limit: Int
    private(set) var pending = Data()

    init(limit: Int = maximumFrameBytes) {
        precondition(limit > 0)
        self.limit = limit
    }
    mutating func reset() { pending = Data() }
    mutating func append(_ data: Data, onLine: (Data) -> Void) throws {
        var start = data.startIndex
        while start < data.endIndex {
            let newline = data[start...].firstIndex(of: 0x0A)
            let end = newline ?? data.endIndex
            guard data.distance(from: start, to: end) <= limit - pending.count else {
                reset()
                throw CodexAppServerError.responseTooLarge
            }
            pending.append(contentsOf: data[start..<end])
            guard let newline else { return }
            let line = pending
            reset()
            if !line.isEmpty { onLine(line) }
            start = data.index(after: newline)
        }
    }
}

protocol AccountUsageClient: AnyObject {
    func readAccountIdentity(completion: @escaping (Result<String?, Error>) -> Void)
    func readTokenUsage(completion: @escaping (Result<AccountTokenUsageResponse, Error>) -> Void)
}

enum CodexRuntimeLocator {
    /// Keep host priority stable while supporting both bundle layouts.
    static func locate(in applicationsDirectory: URL = URL(fileURLWithPath: "/Applications"),
                       fileManager: FileManager = .default) -> URL? {
        let layouts = [
            "Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "Contents/Resources/codex"
        ]
        for host in ["ChatGPT.app", "Codex.app", "GPT.app"] {
            for layout in layouts {
                let candidate = applicationsDirectory.appendingPathComponent(host).appendingPathComponent(layout)
                var isDirectory: ObjCBool = false
                if fileManager.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
                   !isDirectory.boolValue, fileManager.isExecutableFile(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        return nil
    }
}

final class CodexAppServerClient: AccountUsageClient {
    typealias JSONDictionary = [String: Any]

    private let queue = DispatchQueue(label: "GPTTouchBarHUD.CodexAppServerClient")

    private var process: Process?
    private var writer: DispatchIO?
    private var pendingWrites = Set<Int>()
    private let requestTimeout: TimeInterval
    private var consecutiveTimeouts = 0
    private var outputPipe: Pipe?
    private var errorPipe: Pipe?
    private var outputBuffer = AppServerLineBuffer()
    private var connectionGeneration = 0
    private let executableURL: URL?
    private let clientVersion: String
    private let diagnostics: DiagnosticRecording
    private let diagnosticSource: DiagnosticConnectionSource
    private var lastRequestResults: [DiagnosticRequestKind: DiagnosticResult] = [:]
    private var isInitialized = false
    private var startCompletions: [(Result<Void, Error>) -> Void] = []
    private var connectionClosedHandler: ((Error) -> Void)?
    private var nextRequestId = 1
    private var pendingResponses: [Int: (Result<Any, Error>) -> Void] = [:]

    private var rateLimitsUpdatedHandler: (() -> Void)?
    private var accountUpdatedHandler: (() -> Void)?
    var onRateLimitsUpdated: (() -> Void)? {
        get { queue.sync { rateLimitsUpdatedHandler } }
        set { queue.async { self.rateLimitsUpdatedHandler = newValue } }
    }
    var onAccountUpdated: (() -> Void)? {
        get { queue.sync { accountUpdatedHandler } }
        set { queue.async { self.accountUpdatedHandler = newValue } }
    }
    var onConnectionClosed: ((Error) -> Void)? {
        get { queue.sync { connectionClosedHandler } }
        set { queue.async { self.connectionClosedHandler = newValue } }
    }

    init(executableURL: URL? = nil, clientVersion: String = CodexAppServerClient.version(),
         diagnostics: DiagnosticRecording = NoopDiagnosticRecorder(),
         diagnosticSource: DiagnosticConnectionSource = .business,
         requestTimeout: TimeInterval = 30) {
        precondition(requestTimeout.isFinite && requestTimeout > 0)
        self.requestTimeout = requestTimeout
        self.executableURL = executableURL
        self.clientVersion = clientVersion
        self.diagnostics = diagnostics
        self.diagnosticSource = diagnosticSource
    }

    static func version(in bundle: Bundle = .main) -> String {
        let version = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return version.flatMap { $0.isEmpty ? nil : $0 } ?? "0.0.0"
    }

    func readAccountIdentity(completion: @escaping (Result<String?, Error>) -> Void) {
        request(method: "account/read", params: ["refreshToken": false], decode: { value in
            guard let response = value as? JSONDictionary else { throw CodexAppServerError.malformedResponse }
            guard let account = response["account"] as? JSONDictionary else { return nil }
            // Account metadata only; never request, persist or log access tokens.
            let data = try JSONSerialization.data(withJSONObject: account, options: .sortedKeys)
            return String(decoding: data, as: UTF8.self)
        }, completion: completion)
    }

    func readTokenUsage(completion: @escaping (Result<AccountTokenUsageResponse, Error>) -> Void) {
        request(method: "account/usage/read", params: nil, decode: Self.decodeResponse, completion: completion)
    }

    func readRateLimits(completion: @escaping (Result<GetAccountRateLimitsResponse, Error>) -> Void) {
        request(method: "account/rateLimits/read", params: nil, decode: Self.decodeResponse, completion: completion)
    }

    private static func decodeResponse<T: Decodable>(_ value: Any) throws -> T {
        guard JSONSerialization.isValidJSONObject(value) else { throw CodexAppServerError.malformedResponse }
        return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: value))
    }

    func start(completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async {
            if self.isInitialized, self.process?.isRunning == true {
                DispatchQueue.main.async {
                    completion(.success(()))
                }
                return
            }
            if !self.startCompletions.isEmpty {
                self.startCompletions.append(completion)
                return
            }

            let startedAt = ProcessInfo.processInfo.systemUptime
            do {
                try self.launchProcess()
                self.startCompletions.append(completion)
                let revision = self.connectionGeneration
                self.initialize { result in
                    self.queue.async {
                        guard self.connectionGeneration == revision else {
                            self.diagnostics.record(.connection(source: self.diagnosticSource, phase: .staleCallback,
                                                                generation: UInt64(revision), result: .stale))
                            return
                        }
                        switch result {
                        case .success:
                            self.isInitialized = true
                            self.recordConnection(.initialize, durationMilliseconds: Self.elapsed(since: startedAt))
                            self.finishStarting(.success(()))
                        case .failure(let error):
                            self.recordConnection(.initialize, result: Self.diagnosticResult(for: error),
                                                  durationMilliseconds: Self.elapsed(since: startedAt))
                            self.closeConnection(error)
                        }
                    }
                }
            } catch {
                self.recordConnection(.start, result: Self.diagnosticResult(for: error), durationMilliseconds: Self.elapsed(since: startedAt))
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    func stop() {
        queue.async {
            if self.process != nil { self.recordConnection(.exit, result: .stopped) }
            self.closeConnection(CodexAppServerError.processUnavailable)
        }
    }

    /// Queue-confined cleanup also invalidates callbacks already queued by old pipes.
    private func closeConnection(_ error: Error, notify: Bool = false) {
        let handler = notify && isInitialized ? connectionClosedHandler : nil
        isInitialized = false
        connectionGeneration += 1
        process?.terminationHandler = nil
        outputPipe?.fileHandleForReading.readabilityHandler = nil
        errorPipe?.fileHandleForReading.readabilityHandler = nil
        writer?.close(flags: .stop)
        writer = nil
        pendingWrites.removeAll()
        consecutiveTimeouts = 0
        // Release read handles with their pipes. An in-flight readability callback
        // retains its handle until it finishes; do not close it underneath the read.
        if process?.isRunning == true { process?.terminate() }
        process = nil
        outputPipe = nil
        errorPipe = nil
        outputBuffer.reset()
        failPendingResponses(error)
        finishStarting(.failure(error))
        if let handler { DispatchQueue.main.async { handler(error) } }
    }

    private func finishStarting(_ result: Result<Void, Error>) {
        let completions = startCompletions
        startCompletions.removeAll()
        for completion in completions { DispatchQueue.main.async { completion(result) } }
    }

    private func launchProcess() throws {
        closeConnection(CodexAppServerError.processUnavailable)
        guard let codexURL = executableURL ?? CodexRuntimeLocator.locate() else {
            recordConnection(.runtime, result: .missing)
            throw CodexAppServerError.runtimeNotFound
        }

        recordConnection(.runtime)
        let process = Process()
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()

        process.executableURL = codexURL
        process.arguments = ["app-server", "--listen", "stdio://"]
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        let generation = connectionGeneration

        outputPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                return
            }
            self?.queue.async {
                guard let self else { return }
                guard self.connectionGeneration == generation else {
                    self.diagnostics.record(.connection(source: self.diagnosticSource, phase: .staleCallback,
                                                        generation: UInt64(generation), result: .stale))
                    return
                }
                self.consumeOutput(data)
            }
        }

        errorPipe.fileHandleForReading.readabilityHandler = { handle in
            _ = handle.availableData
        }

        process.terminationHandler = { [weak self] terminated in
            let exitStatus = Int(terminated.terminationStatus)
            self?.queue.async {
                guard let self else { return }
                guard self.connectionGeneration == generation else {
                    self.diagnostics.record(.connection(source: self.diagnosticSource, phase: .staleCallback,
                                                        generation: UInt64(generation), result: .stale))
                    return
                }
                self.recordConnection(.exit, result: .unavailable, exitStatus: exitStatus)
                self.closeConnection(CodexAppServerError.processUnavailable, notify: true)
            }
        }

        let handle = inputPipe.fileHandleForWriting
        // A closed child stdin must fail this stream without signaling the HUD.
        guard fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw CodexAppServerError.processUnavailable
        }
        try process.run()
        recordConnection(.start)

        self.process = process
        // DispatchIO serializes complete frames away from the state/deadline queue.
        // Close only after outstanding operations have relinquished the descriptor.
        writer = DispatchIO(type: .stream, fileDescriptor: handle.fileDescriptor, queue: queue) { _ in
            try? handle.close()
        }
        self.outputPipe = outputPipe
        self.errorPipe = errorPipe
    }

    private func initialize(completion: @escaping (Result<Void, Error>) -> Void) {
        let capabilities: JSONDictionary = [
            "experimentalApi": true,
            "requestAttestation": false,
            "optOutNotificationMethods": [String]()
        ]

        let params: JSONDictionary = [
            "clientInfo": [
                "name": "gpt-touchbar-hud",
                "title": AppIdentity.productName,
                "version": clientVersion
            ],
            "capabilities": capabilities
        ]

        send(method: "initialize", params: params) { completion($0.map { _ in () }) }
    }

    private func request<T>(method: String, params: Any?, decode: @escaping (Any) throws -> T,
                            completion: @escaping (Result<T, Error>) -> Void) {
        queue.async {
            self.send(method: method, params: params) { result in
                let decoded = Result { try decode(result.get()) }
                DispatchQueue.main.async { completion(decoded) }
            }
        }
    }

    private func send(method: String, params: Any?, completion: @escaping (Result<Any, Error>) -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        let kind = Self.requestKind(method)
        let startedAt = ProcessInfo.processInfo.systemUptime
        let revision = connectionGeneration
        guard let writer, process?.isRunning == true else {
            recordRequest(kind, result: .unavailable, revision: revision, startedAt: startedAt)
            completion(.failure(CodexAppServerError.processUnavailable))
            return
        }

        let requestId = nextRequestId
        nextRequestId += 1
        pendingResponses[requestId] = { [weak self] result in
            let classification: DiagnosticResult
            switch result {
            case .success: classification = .success
            case .failure(let error): classification = Self.diagnosticResult(for: error)
            }
            self?.recordRequest(kind, result: classification, revision: revision, startedAt: startedAt)
            completion(result)
        }
        queue.asyncAfter(deadline: .now() + requestTimeout) { [weak self] in
            guard let self, let callback = self.pendingResponses.removeValue(forKey: requestId) else { return }
            callback(.failure(CodexAppServerError.requestTimedOut))
            self.consecutiveTimeouts += 1
            // A partially written frame cannot safely be skipped on a byte stream.
            if self.pendingWrites.contains(requestId) || self.consecutiveTimeouts >= 2 {
                self.closeConnection(CodexAppServerError.requestTimedOut, notify: true)
            }
        }

        var payload: JSONDictionary = ["id": requestId, "method": method]
        if let params { payload["params"] = params }
        do {
            var frame = try JSONSerialization.data(withJSONObject: payload)
            frame.append(0x0A)
            let data = frame.withUnsafeBytes { DispatchData(bytes: $0) }
            pendingWrites.insert(requestId)
            writer.write(offset: 0, data: data, queue: queue) { [weak self] done, _, error in
                guard let self, self.connectionGeneration == revision, done || error != 0 else { return }
                self.pendingWrites.remove(requestId)
                if error != 0 {
                    self.closeConnection(CodexAppServerError.processUnavailable, notify: true)
                }
            }
        } catch {
            pendingResponses.removeValue(forKey: requestId)?(.failure(error))
        }
    }

    private func consumeOutput(_ data: Data) {
        do { try outputBuffer.append(data) { self.consumeLine($0) } }
        catch {
            recordConnection(.request, result: Self.diagnosticResult(for: error))
            closeConnection(error, notify: true)
        }
    }

    private func consumeLine(_ data: Data) {
        guard
            let object = try? JSONSerialization.jsonObject(with: data),
            let message = object as? JSONDictionary
        else {
            return
        }

        if let method = message["method"] as? String {
            if method == "account/updated" || method == "account/login/completed" {
                if let handler = accountUpdatedHandler { DispatchQueue.main.async { handler() } }
            }
            if method == "account/rateLimits/updated" {
                if let handler = rateLimitsUpdatedHandler { DispatchQueue.main.async { handler() } }
            }
            return
        }

        guard let id = intRequestId(from: message["id"]) else {
            return
        }

        guard let completion = pendingResponses.removeValue(forKey: id) else {
            return
        }

        consecutiveTimeouts = 0
        if let error = message["error"] as? JSONDictionary {
            let message = error["message"] as? String ?? "Codex app-server returned an error."
            completion(.failure(CodexAppServerError.serverError(message)))
            return
        }

        guard let result = message["result"] else {
            completion(.failure(CodexAppServerError.missingResult))
            return
        }

        completion(.success(result))
    }

    private func intRequestId(from value: Any?) -> Int? {
        if let id = value as? Int {
            return id
        }
        if let number = value as? NSNumber {
            return number.intValue
        }
        if let string = value as? String {
            return Int(string)
        }
        return nil
    }

    private func recordConnection(_ phase: DiagnosticConnectionPhase, result: DiagnosticResult = .success,
                                  durationMilliseconds: Int? = nil, exitStatus: Int? = nil) {
        diagnostics.record(.connection(source: diagnosticSource, phase: phase,
                                       generation: UInt64(connectionGeneration), result: result,
                                       durationMilliseconds: durationMilliseconds, exitStatus: exitStatus))
    }

    private func recordRequest(_ request: DiagnosticRequestKind, result: DiagnosticResult,
                               revision: Int, startedAt: TimeInterval) {
        // Stable successful polling is silent; failures and recovery remain observable.
        guard result != .success || lastRequestResults[request] != .success else { return }
        let previous = lastRequestResults.updateValue(result, forKey: request)
        let phase: DiagnosticConnectionPhase = result == .timedOut ? .timeout
            : (result == .success && previous != nil && previous != .success ? .recovered : .request)
        diagnostics.record(.connection(source: diagnosticSource, phase: phase, generation: UInt64(revision),
                                       request: request, result: result,
                                       durationMilliseconds: Self.elapsed(since: startedAt)))
    }

    static func diagnosticResult(for error: Error) -> DiagnosticResult {
        guard let error = error as? CodexAppServerError else { return .failed }
        switch error {
        case .runtimeNotFound: return .missing
        case .processUnavailable: return .unavailable
        case .malformedResponse: return .malformedResponse
        case .serverError: return .serverError
        case .missingResult: return .missingResult
        case .requestTimedOut: return .timedOut
        case .responseTooLarge: return .responseTooLarge
        }
    }

    private static func requestKind(_ method: String) -> DiagnosticRequestKind {
        switch method {
        case "initialize": return .initialize
        case "account/read": return .accountRead
        case "account/rateLimits/read": return .rateLimitsRead
        case "account/usage/read": return .tokenUsageRead
        default: return .other
        }
    }

    private static func elapsed(since start: TimeInterval) -> Int {
        Int(min(86_400_000, max(0, (ProcessInfo.processInfo.systemUptime - start) * 1_000)))
    }

    private func failPendingResponses(_ error: Error) {
        let completions = pendingResponses.values
        pendingResponses.removeAll()

        completions.forEach { completion in
            completion(.failure(error))
        }
    }
}
