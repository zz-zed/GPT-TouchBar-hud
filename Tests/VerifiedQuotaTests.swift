#if HUD_SHARED_CORE_TESTS
@testable import HUDCoreTestSupport
#endif
import Foundation

private final class FakeQuotaClient: RateLimitClient {
    var onRateLimitsUpdated: (() -> Void)?
    var onAccountUpdated: (() -> Void)?
    var onConnectionClosed: ((Error) -> Void)?
    var startResult: Result<Void, Error> = .success(())
    var starts = 0
    var stops = 0
    var identityReads = 0
    var deferStart = false
    var pendingStarts: [(Result<Void, Error>) -> Void] = []
    var quotaReads = 0
    var account: String? = "account-a"
    var identities: [Result<String?, Error>] = []
    var deferred = false
    var quota: Result<GetAccountRateLimitsResponse, Error> = .success(response(remaining: 70))
    var pending: [(Result<GetAccountRateLimitsResponse, Error>) -> Void] = []
    func start(completion: @escaping (Result<Void, Error>) -> Void) {
        starts += 1
        if deferStart { pendingStarts.append(completion) } else { completion(startResult) }
    }
    func stop() { stops += 1 }
    func readAccountIdentity(completion: @escaping (Result<String?, Error>) -> Void) {
        identityReads += 1
        completion(identities.isEmpty ? .success(account) : identities.removeFirst())
    }
    func readRateLimits(completion: @escaping (Result<GetAccountRateLimitsResponse, Error>) -> Void) {
        quotaReads += 1
        if deferred { pending.append(completion) } else { completion(quota) }
    }
    func readTokenUsage(completion: @escaping (Result<AccountTokenUsageResponse, Error>) -> Void) {
        completion(.failure(CodexAppServerError.missingResult))
    }
}

private func response(remaining: Double) -> GetAccountRateLimitsResponse {
    GetAccountRateLimitsResponse(rateLimits: RateLimitSnapshot(limitId: "codex", limitName: nil,
        primary: RateLimitWindow(usedPercent: 100 - remaining, windowDurationMins: 300,
                                 resetsAt: Date().addingTimeInterval(3600).timeIntervalSince1970),
        secondary: nil, credits: nil), rateLimitsByLimitId: nil, rateLimitResetCredits: nil)
}

private final class QuotaObserver: RateLimitStoreDelegate {
    var states: [RateLimitDisplayState] = []
    func rateLimitStore(_ store: RateLimitStore, didUpdate state: RateLimitDisplayState) { states.append(state) }
}

private final class RetryObserver: DiagnosticRecording {
    var delays: [Int] = []
    func record(_ event: DiagnosticEvent) {
        if case .connection(_, .retry, _, _, _, _, _, let delay?, _, .store) = event {
            delays.append(delay)
        }
    }
}

@main enum VerifiedQuotaTests {
    static var checks = 0
    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        precondition(condition(), message); checks += 1
    }
    static func main() throws {
        if CommandLine.arguments.contains("app-server") { try fixtureServer(); return }
        let client = FakeQuotaClient()
        let reader = VerifiedQuotaReader(client: client)
        var result: Result<VerifiedQuotaSnapshot, Error>?
        reader.read { result = $0 }
        let first = try! result!.get()
        check(first.accountKey?.count == 64, "Verified ownership has a SHA256 key")
        check(first.accountKey != "account-a", "Raw identity cannot enter preferences")
        client.account = "account-b"
        reader.read { result = $0 }
        check(try! result!.get().accountKey != first.accountKey, "Accounts have separate keys")
        client.identities = [.success("a"), .success("b")]
        reader.read { result = $0 }
        if case .failure(let error) = result { check(error is QuotaIdentityError, "Reject account changing during read") }
        else { preconditionFailure("Mixed-account response accepted") }
        client.identities = [.success("a"), .success(nil)]
        reader.read { result = $0 }
        if case .failure(let error) = result { check(error is QuotaIdentityError, "Reject losing account after read") }
        else { preconditionFailure("Unverified response accepted") }
        client.account = nil
        reader.read { result = $0 }
        check(try! result!.get().accountKey == nil, "Older hosts retain quota display without alert ownership")
        client.account = "account-a"
        client.quota = .failure(CodexAppServerError.requestTimedOut)
        reader.read { result = $0 }
        if case .failure = result { checks += 1 } else { preconditionFailure("Quota failure accepted") }

        let asynchronous = FakeQuotaClient()
        asynchronous.deferred = true
        let observer = QuotaObserver()
        let store = RateLimitStore(client: asynchronous)
        store.delegate = observer
        store.start()
        check(asynchronous.pending.count == 1, "One request initially")
        let old = asynchronous.pending.removeFirst()
        asynchronous.account = "account-b"
        asynchronous.onAccountUpdated?()
        check(store.verifiedAccountKey == nil && observer.states.last?.lastUpdated == nil, "Account event clears ownership and snapshot")
        check(asynchronous.pending.count == 1, "Account event starts replacement request")
        old(.success(response(remaining: 5)))
        check(observer.states.last?.fiveHour == nil, "Old callback cannot restore old quota")
        asynchronous.pending.removeFirst()(.success(response(remaining: 65)))
        check(observer.states.last?.fiveHour?.remainingPercent == 65, "New account quota is displayed")
        check(store.verifiedAccountKey != nil, "Only replacement response grants alert ownership")
        store.refresh()
        let stopped = asynchronous.pending.removeFirst()
        store.stop()
        let count = observer.states.count
        stopped(.success(response(remaining: 1)))
        check(observer.states.count == count && store.verifiedAccountKey == nil, "Stopped request cannot publish or alert")
        testConnectionRecovery()
        testSuspensionAndTimeouts()
        testUnlockQuotaRecovery()
        testReadFailureBackoff()
        testPipeFailures()
        testWindowClassification()
        print("Verified quota checks passed: \(checks)")
    }

    static func spin(_ duration: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(duration))
    }

    static func spinUntil(_ condition: () -> Bool) {
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while !condition() && ProcessInfo.processInfo.systemUptime < deadline { spin(0.002) }
        check(condition(), "Connection callback must arrive within the bounded wait")
    }

    static func testConnectionRecovery() {
        let failed = FakeQuotaClient()
        failed.startResult = .failure(CodexAppServerError.processUnavailable)
        let manual = RateLimitStore(client: failed, retryDelays: [1])
        let observer = QuotaObserver(); manual.delegate = observer
        manual.start()
        check(failed.quotaReads == 0, "Failed startup does not read an unavailable connection")
        failed.startResult = .success(())
        manual.start()
        check(failed.starts == 2 && observer.states.last?.fiveHour != nil,
              "Manual refresh reconnects after initial startup failure")
        manual.stop()

        let recovering = FakeQuotaClient()
        recovering.startResult = .failure(CodexAppServerError.runtimeNotFound)
        let automatic = RateLimitStore(client: recovering, retryDelays: [0.03])
        automatic.start()
        recovering.startResult = .success(())
        spin(0.12)
        check(recovering.starts == 2 && automatic.verifiedAccountKey != nil,
              "Initial failure automatically recovers when runtime becomes available")
        recovering.onConnectionClosed?(CodexAppServerError.processUnavailable)
        check(automatic.verifiedAccountKey == nil, "Disconnect immediately invalidates alert ownership")
        spin(0.12)
        check(recovering.starts == 3 && automatic.verifiedAccountKey != nil,
              "An idle connection exit reconnects without waiting for a quota request")
        recovering.quota = .failure(CodexAppServerError.processUnavailable)
        automatic.refresh()
        recovering.quota = .success(response(remaining: 70))
        spin(0.12)
        check(recovering.starts == 4, "Unavailable read also transitions into connection recovery")
        let obsoleteDisconnect = recovering.onConnectionClosed
        automatic.stop(); automatic.start()
        obsoleteDisconnect?(CodexAppServerError.processUnavailable)
        spin(0.12)
        check(recovering.starts == 5 && automatic.verifiedAccountKey != nil,
              "A disconnect callback from an older lifecycle cannot disturb the new connection")
        automatic.stop()

        let delayed = FakeQuotaClient(); delayed.deferStart = true
        let merging = RateLimitStore(client: delayed, retryDelays: [0.03])
        merging.start(); merging.start(); merging.refresh()
        check(delayed.starts == 1 && delayed.quotaReads == 0,
              "Repeated refreshes merge while initialization is pending")
        let stale = delayed.pendingStarts.removeFirst()
        merging.stop(); merging.start()
        stale(.success(()))
        check(delayed.quotaReads == 0, "Stopped initialization cannot launch an old refresh")
        delayed.pendingStarts.removeFirst()(.success(()))
        check(delayed.starts == 2 && delayed.quotaReads == 1, "Only the current initialization publishes quota")
        merging.stop()

        let stopped = FakeQuotaClient(); stopped.startResult = .failure(CodexAppServerError.processUnavailable)
        let noRetry = RateLimitStore(client: stopped, retryDelays: [0.03])
        noRetry.start(); noRetry.stop(); spin(0.12)
        check(stopped.starts == 1, "Stopping monitoring cancels scheduled reconnection")

        let crashing = FakeQuotaClient(); crashing.startResult = .failure(CodexAppServerError.processUnavailable)
        let retries = RetryObserver()
        let backoff = RateLimitStore(client: crashing, retryDelays: [0.03, 0.25], diagnostics: retries)
        backoff.start(); spinUntil { crashing.starts >= 2 }
        check(crashing.starts == 2, "Repeated startup failures back off instead of retrying at the initial frequency")
        check(retries.delays == [30, 250], "Startup failures advance the scheduled retry delay")
        crashing.startResult = .success(())
        spinUntil { crashing.starts >= 3 }
        check(crashing.starts == 3, "Retry delay remains bounded and still permits recovery")
        let disconnectedAt = ProcessInfo.processInfo.systemUptime
        crashing.onConnectionClosed?(CodexAppServerError.processUnavailable)
        check(retries.delays == [30, 250, 250], "A brief successful handshake does not reset crash-loop backoff")
        spinUntil { crashing.starts >= 4 }
        check(ProcessInfo.processInfo.systemUptime - disconnectedAt >= 0.24,
              "Reconnect timer honors the retained crash-loop delay")
        check(crashing.starts == 4, "Crash-loop backoff eventually reconnects")
        backoff.stop()
    }

    static func testUnlockQuotaRecovery() {
        let client = FakeQuotaClient()
        let observer = QuotaObserver()
        let store = RateLimitStore(client: client, retryDelays: [0.03, 0.05])
        store.delegate = observer
        store.start()
        store.setSuspended(true)
        client.account = "account-b"
        client.quota = .failure(CodexAppServerError.serverError("temporarily unavailable"))
        store.setSuspended(false)
        check(observer.states.last?.fiveHour == nil, "Unlock never displays the previous account on failure")
        spinUntil { client.quotaReads >= 3 }
        client.quota = .success(response(remaining: 42))
        spinUntil { observer.states.last?.fiveHour?.remainingPercent == 42 }
        spin(0.12)
        check(client.starts == 2 && client.quotaReads == 4 && store.verifiedAccountKey != nil,
              "Transient errors retry on the live connection and success restores normal polling")
        store.setSuspended(true)
        client.quota = .failure(CodexAppServerError.serverError("temporarily unavailable"))
        store.setSuspended(false)
        store.setSuspended(true)
        spin(0.1)
        check(client.quotaReads == 5, "Lock cancels the pending quota retry")
        store.stop()
    }

    static func testReadFailureBackoff() {
        let client = FakeQuotaClient()
        let retries = RetryObserver()
        let store = RateLimitStore(client: client, retryDelays: [0.03, 0.08], diagnostics: retries)
        store.start()
        client.quota = .failure(CodexAppServerError.serverError("temporarily unavailable"))
        store.refresh(); store.refresh()
        client.account = "account-b"
        client.onAccountUpdated?()
        check(client.stops == 0, "A new account starts its own failure streak")
        client.quota = .success(response(remaining: 71))
        store.refresh()
        client.quota = .failure(CodexAppServerError.serverError("temporarily unavailable"))
        store.refresh(); store.refresh()
        check(client.stops == 0, "Success clears previous read failures")
        let oldClose = client.onConnectionClosed
        client.quota = .failure(CodexAppServerError.requestTimedOut)
        store.refresh()
        check(client.stops == 1 && store.verifiedAccountKey == nil, "Mixed failures close the stale connection")
        client.quota = .failure(CodexAppServerError.serverError("temporarily unavailable"))
        spinUntil { client.starts == 2 }
        oldClose?(CodexAppServerError.processUnavailable)
        spinUntil { client.stops == 2 }
        check(retries.delays == [30, 80], "Repeated failures back off across successful handshakes")
        store.setSuspended(true)
        spin(0.15)
        check(client.starts == 2, "Lock cancels reconnect after repeated server errors")
        store.stop()
    }

    static func testSuspensionAndTimeouts() {
        let client = FakeQuotaClient()
        let observer = QuotaObserver()
        let store = RateLimitStore(client: client, retryDelays: [0.03])
        store.delegate = observer
        store.setSuspended(true)
        store.start(); store.refresh()
        check(client.starts == 0, "Starting while suspended performs no work")
        store.setSuspended(false); store.setSuspended(false)
        check(store.quotaReadCount == 1 && client.quotaReads == 1, "Duplicate wake requests share one refresh")
        let oldAccountEvent = client.onAccountUpdated
        let oldQuotaEvent = client.onRateLimitsUpdated
        client.deferred = true
        store.refresh()
        store.setSuspended(true); store.setSuspended(true)
        let reads = client.identityReads
        client.pending.removeFirst()(.success(response(remaining: 2)))
        oldAccountEvent?(); oldQuotaEvent?(); store.refresh()
        check(client.identityReads == reads && client.stops == 1, "Suspension cancels follow-up reads and stops once")
        check(observer.states.last?.fiveHour == nil && store.verifiedAccountKey == nil, "Suspension drops prior account data")
        client.deferred = false
        client.account = "account-b"
        client.quota = .success(response(remaining: 64))
        store.setSuspended(false)
        oldAccountEvent?(); oldQuotaEvent?()
        check(observer.states.last?.fiveHour?.remainingPercent == 64 && client.quotaReads == 3,
              "Old events cannot invalidate the resumed account")
        client.quota = .failure(CodexAppServerError.requestTimedOut)
        store.refresh()
        check(client.stops == 1, "A single endpoint timeout does not restart a responsive process")
        store.refresh()
        check(client.stops == 2 && observer.states.last?.fiveHour == nil, "Repeated timeouts close the stale connection")
        client.quota = .success(response(remaining: 48))
        spinUntil { store.verifiedAccountKey != nil }
        check(client.starts == 3 && observer.states.last?.fiveHour?.remainingPercent == 48,
              "Timeout retry reconnects and verifies the new snapshot")
        client.onConnectionClosed?(CodexAppServerError.processUnavailable)
        store.setSuspended(true)
        spin(0.1)
        check(client.starts == 3, "Suspension cancels scheduled retries")
        store.stop(); store.setSuspended(false)
        check(client.starts == 3, "A wake cannot revive a stopped store")
    }

    // Run a second copy of this test executable, never an installed host.
    private static func fixtureServer() throws {
        var mode = ""
        var failQuota = false
        while let line = readLine() {
            let message = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
            let id = message["id"] as! Int
            let method = message["method"] as! String
            func reply(_ value: [String: Any]) throws {
                var data = try JSONSerialization.data(withJSONObject: ["id": id, "result": value])
                data.append(10)
                try FileHandle.standardOutput.write(contentsOf: data)
            }
            if method == "initialize" {
                let params = message["params"] as! [String: Any]
                mode = (params["clientInfo"] as! [String: Any])["version"] as! String
                failQuota = mode == "serverErrors" && id == 1
                if mode == "broken" { try FileHandle.standardInput.close() }
                try reply([:])
                if mode == "blocked" || mode == "broken" || (mode == "reconnect" && id == 1) {
                    Thread.sleep(forTimeInterval: 8)
                    return
                }
            } else if method == "account/read" {
                if mode == "late" && id == 2 { Thread.sleep(forTimeInterval: 0.55) }
                try reply(["account": ["sequence": id == 2 ? "old" : "current"]])
            } else if method == "account/rateLimits/read" {
                if failQuota {
                    var data = try JSONSerialization.data(withJSONObject: ["id": id, "error": ["message": "unavailable"]])
                    data.append(10)
                    try FileHandle.standardOutput.write(contentsOf: data)
                    continue
                }
                try reply(["rateLimits": ["primary": ["usedPercent": 40, "windowDurationMins": 300]]])
            } else {
                try reply(["summary": ["lifetimeTokens": 17]])
            }
        }
    }

    static func testPipeFailures() {
        func makeClient(_ mode: String, timeout: TimeInterval = 0.4) -> CodexAppServerClient {
            CodexAppServerClient(executableURL: URL(fileURLWithPath: CommandLine.arguments[0]),
                                 clientVersion: mode, requestTimeout: timeout)
        }
        func start(_ client: CodexAppServerClient) {
            var started = false
            client.start { if case .success = $0 { started = true } }
            spinUntil { started }
        }
        for shouldStop in [true, false] {
            let blocked = makeClient("blocked", timeout: shouldStop ? 6 : 0.4)
            var closes = 0
            blocked.onConnectionClosed = { _ in closes += 1 }
            start(blocked)
            // More than a pipe buffer of frames after a successful handshake.
            let count = 2200
            var completions = [Int](repeating: 0, count: count)
            var completed = 0
            for index in completions.indices {
                blocked.readAccountIdentity { result in
                    guard case .failure = result, Thread.isMainThread else { preconditionFailure("Expected main-thread failure") }
                    completions[index] += 1
                    completed += 1
                }
            }
            if shouldStop { blocked.stop() }
            spinUntil { completed >= count }
            spin(0.05)
            check(completions.allSatisfy { $0 == 1 }, "A stalled write never blocks cancellation or duplicates callbacks")
            check(closes == (shouldStop ? 0 : 1), "Only an automatic deadline reports a connection loss")
            blocked.stop()
        }
        let broken = makeClient("broken")
        var closed = 0, failed = 0
        broken.onConnectionClosed = { _ in closed += 1 }
        start(broken)
        broken.readAccountIdentity { if case .failure(CodexAppServerError.processUnavailable) = $0 { failed += 1 } }
        spinUntil { failed == 1 && closed == 1 }
        broken.stop()

        let late = makeClient("late")
        start(late)
        var results: [Result<String?, Error>] = []
        late.readAccountIdentity { results.append($0) }
        spinUntil { !results.isEmpty }
        late.readAccountIdentity { results.append($0) }
        spinUntil { results.count == 2 }
        guard case .failure(CodexAppServerError.requestTimedOut) = results[0] else { preconditionFailure("Expected timeout") }
        check((try? results[1].get())?.contains("current") == true, "Late reply does not satisfy a newer request")
        late.stop()

        let failing = RateLimitStore(client: makeClient("serverErrors", timeout: 2), retryDelays: [0.03])
        let recovered = QuotaObserver()
        failing.delegate = recovered
        failing.start()
        spinUntil { failing.verifiedAccountKey != nil }
        check(failing.quotaReadCount == 4 && recovered.states.last?.fiveHour?.remainingPercent == 60,
              "Three server errors replace a responsive child and verify the replacement quota")
        failing.stop()

        let store = RateLimitStore(client: makeClient("reconnect"), retryDelays: [0.03])
        let observer = QuotaObserver()
        store.delegate = observer
        store.start()
        spinUntil { store.verifiedAccountKey != nil }
        check(store.quotaReadCount == 2 && observer.states.last?.fiveHour?.remainingPercent == 60,
              "A silent initialized child is replaced and the replacement is verified")
        store.stop()
    }

    static func testWindowClassification() {
        func window(_ duration: Double?, _ remaining: Double) -> RateLimitWindow {
            RateLimitWindow(usedPercent: 100 - remaining, windowDurationMins: duration, resetsAt: nil)
        }
        let cases: [(Double?, Double?, Double?, Double?)] = [
            (300, 10080, 90, 80), (10080, 300, 80, 90),
            (10080, 1440, nil, 90), (300, 1440, 90, nil),
            (1440, 43200, nil, nil), (nil, nil, 90, 80),
            (nil, 10080, 90, 80), (10080, nil, 80, 90),
            (300, nil, 90, 80), (nil, 300, 80, 90),
            (300, 300, 90, nil), (10080, 10080, nil, 90),
            (300, 10141, 90, nil), (270, 10020, nil, 80)
        ]
        for (primary, secondary, fiveHour, weekly) in cases {
            let result = RateLimitWindowClassifier.classify(primary: window(primary, 90), secondary: window(secondary, 80))
            check(result.fiveHour?.remainingPercent == fiveHour && result.weekly?.remainingPercent == weekly,
                  "Classification respects explicit duration and slot identity: \(String(describing: primary))/\(String(describing: secondary))")
        }
        for duration in [1440.0, 43200, 0, -1, .infinity, .nan] {
            let result = RateLimitWindowClassifier.classify(primary: window(duration, 90), secondary: nil)
            check(result.fiveHour == nil && result.weekly == nil, "Unsupported single window never becomes a weekly meter")
        }
        let weekly = RateLimitWindowClassifier.classify(primary: window(10080, 90), secondary: nil)
        check(weekly.fiveHour == nil && weekly.weekly?.remainingPercent == 90, "Explicit weekly-only response stays weekly-only")
        let legacy = RateLimitWindowClassifier.classify(primary: nil, secondary: window(nil, 80))
        check(legacy.fiveHour == nil && legacy.weekly?.remainingPercent == 80, "Legacy single window keeps its existing weekly presentation")
        let empty = RateLimitWindowClassifier.classify(primary: nil, secondary: nil)
        check(empty.fiveHour == nil && empty.weekly == nil, "An empty response has no inferred quota")
    }
}
