import Foundation
import Security
import LocalAuthentication

protocol APICostCredentialVault: AnyObject {
    func read() throws -> String?
    func save(_ key: String) throws
    func remove() throws
}

/// Used only by the application after user opt-in. Never enumerates other credentials.
final class APICostKeychain: APICostCredentialVault {
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.gpt-touchbar-hud.api-costs",
         kSecAttrAccount as String: "admin-api-key",
         kSecAttrSynchronizable as String: false]
    }
    func read() throws -> String? {
        var query = self.query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        // Background refresh must not trigger a Keychain prompt.
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess,
              let data = item as? Data, let key = String(data: data, encoding: .utf8), !key.isEmpty else { throw APICostError.credentialStorage }
        return key
    }
    func save(_ key: String) throws {
        let value: [String: Any] = [kSecValueData as String: Data(key.utf8)]
        let result = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if result == errSecItemNotFound {
            var attributes = query.merging(value) { _, value in value }
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else { throw APICostError.credentialStorage }
        } else if result != errSecSuccess { throw APICostError.credentialStorage }
    }
    func remove() throws {
        let result = SecItemDelete(query as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else { throw APICostError.credentialStorage }
    }
}

/// All state changes and client completions are serialized on the main thread.
final class APICostStore {
    static let enabledKey = "apiCosts.enabled"
    static let configuredKey = "apiCosts.configured"
    private static let repairKey = "apiCosts.credentialNeedsRepair"
    private let client: APICostFetching
    private let vault: APICostCredentialVault
    private let vaultQueue = DispatchQueue(label: "GPTTouchBarHUD.APICostCredentials", qos: .userInitiated)
    private let defaults: UserDefaults
    private let now: () -> Date
    private let schedulesTimers: Bool
    private var timer: Timer?
    var hasScheduledTimer: Bool { timer?.isValid == true }
    private(set) var refreshRequestCount = 0
    private var removalID: UUID?
    private var request: APICostCancellation?
    private var validation: APICostCancellation?
    private var generation = UUID()
    private var validationGeneration = UUID()
    private var running = false
    private var suspended = false
    private var nextAutomatic = Date.distantPast
    private var lastAttempt: Date?
    private var rateLimitedUntil = Date.distantPast
    private var validationRetryAfter = Date.distantPast
    private var failures = 0
    private(set) var state = APICostViewState()
    var onChange: ((APICostViewState) -> Void)?

    init(client: APICostFetching = APICostClient(), vault: APICostCredentialVault = APICostKeychain(),
         defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init, schedulesTimers: Bool = true) {
        self.client = client; self.vault = vault; self.defaults = defaults; self.now = now; self.schedulesTimers = schedulesTimers
        state.configured = defaults.bool(forKey: Self.configuredKey)
        state.enabled = state.configured && defaults.bool(forKey: Self.enabledKey)
        if defaults.bool(forKey: Self.repairKey) {
            state.enabled = false
            state.error = .credentialStorage
        }
        state.period = .month(containing: now())
    }
    deinit { timer?.invalidate(); request?.cancel(); validation?.cancel() }
    func start() {
        guard !running else { return }
        running = true
        tick()
    }
    private func updateTimer() {
        guard schedulesTimers, running, !suspended, state.visible else {
            timer?.invalidate()
            timer = nil
            return
        }
        if timer == nil {
            let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in self?.tick() }
            timer.tolerance = 3
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }
    func stop() {
        running = false
        invalidateRequest(); invalidateValidation()
        state.snapshot = nil
        publish()
    }
    func setSuspended(_ value: Bool) {
        guard suspended != value else { return }
        suspended = value
        if value { invalidateRequest(); invalidateValidation(); publish() }
        else { tick() }
    }
    func setEnabled(_ value: Bool) {
        guard state.configured else { return }
        if value && defaults.bool(forKey: Self.repairKey) {
            state.validationError = .credentialStorage
            publish()
            return
        }
        state.enabled = value
        defaults.set(value, forKey: Self.enabledKey)
        invalidateRequest(); invalidateValidation()
        if value { nextAutomatic = .distantPast; tick() } else { publish() }
    }
    func disconnect() {
        invalidateRequest(); invalidateValidation()
        let id = UUID()
        removalID = id
        defaults.removeObject(forKey: Self.enabledKey)
        vaultQueue.async { [weak self, vault] in
            let result = Result { try vault.remove() }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.removalID == id else { return }
                self.removalID = nil
                switch result {
                case .success:
                    self.defaults.removeObject(forKey: Self.configuredKey)
                    self.defaults.removeObject(forKey: Self.repairKey)
                case .failure:
                    // Keep a disabled entry so the user can retry removal.
                    self.state.configured = true
                    self.state.validationError = .credentialStorage
                    self.publish()
                }
            }
        }
        state = APICostViewState(); state.period = .month(containing: now())
        lastAttempt = nil; failures = 0; nextAutomatic = .distantPast
        // Preserve server backoff across local disconnect/reconnect attempts.
        publish()
    }
    func cancelValidation() {
        invalidateValidation()
        publish()
    }
    private func invalidateValidation() {
        validationGeneration = UUID(); validation?.cancel(); validation = nil
        state.validating = false; state.validationError = nil
    }
    func validateAndConnect(_ candidate: String, completion: @escaping (Bool) -> Void) {
        guard running, !suspended else { completion(false); return }
        invalidateValidation()
        guard now() >= max(validationRetryAfter, rateLimitedUntil) else {
            state.validationError = .rateLimited(max(validationRetryAfter, rateLimitedUntil)); publish(); completion(false); return
        }
        let key = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.count <= 4096,
              key.unicodeScalars.allSatisfy({ $0.value >= 33 && $0.value <= 126 }) else {
            state.validationError = .authentication; publish(); completion(false); return
        }
        let id = validationGeneration
        let date = now(), period = APICostPeriod.month(containing: now())
        state.validating = true; publish()
        guard id == validationGeneration else { return }
        validation = client.fetch(key: key, period: period, end: date) { [weak self] result in
            guard let self, self.running, !self.suspended, id == self.validationGeneration else { return }
            self.validation = nil
            switch result {
            case .failure(let error):
                self.state.validating = false
                self.state.validationError = error
                if case .rateLimited(let until) = error {
                    self.validationRetryAfter = until ?? self.now().addingTimeInterval(60)
                }
                self.publish(); completion(false)
            case .success(let snapshot):
                self.saveCandidate(key, snapshot: snapshot, id: id, completion: completion)
            }
        }
    }

    private func saveCandidate(_ key: String, snapshot: APICostSnapshot, id: UUID,
                               completion: @escaping (Bool) -> Void) {
        vaultQueue.async { [weak self, vault] in
            // The main thread never waits on the vault. Resolve ownership before
            // releasing this serial queue to a newer read, save or disconnect.
            do {
                guard DispatchQueue.main.sync(execute: { self?.validationGeneration == id }) else { return }
                let previous = try vault.read()
                guard DispatchQueue.main.sync(execute: { self?.validationGeneration == id }) else { return }
                try vault.save(key)
                let committed = DispatchQueue.main.sync { () -> Bool in
                    guard let self, self.validationGeneration == id else { return false }
                    self.invalidateRequest()
                    self.state.validating = false
                    self.defaults.removeObject(forKey: Self.repairKey)
                    self.defaults.set(true, forKey: Self.configuredKey)
                    self.defaults.set(true, forKey: Self.enabledKey)
                    self.state.configured = true; self.state.enabled = true
                    self.state.period = .month(containing: self.now())
                    self.state.snapshot = snapshot.period == self.state.period ? snapshot : nil
                    self.state.error = nil; self.state.validationError = nil
                    self.failures = 0; self.lastAttempt = self.now()
                    self.nextAutomatic = self.state.snapshot == nil ? .distantPast : self.now().addingTimeInterval(900)
                    self.publish(); completion(true)
                    return true
                }
                if !committed {
                    // Keychain mutations cannot be interrupted once in progress.
                    // Restore the prior item before another operation can read it.
                    do {
                        if let previous { try vault.save(previous) } else { try vault.remove() }
                    } catch {
                        // Never start a queued refresh with an unconfirmed key.
                        DispatchQueue.main.sync {
                            guard let self else { return }
                            self.defaults.set(true, forKey: Self.repairKey)
                            self.defaults.removeObject(forKey: Self.enabledKey)
                            guard self.removalID == nil else { return }
                            self.invalidateRequest()
                            self.defaults.set(true, forKey: Self.configuredKey)
                            self.state.configured = true
                            self.state.enabled = false
                            self.state.snapshot = nil
                            self.state.error = .credentialStorage
                            self.state.validationError = .credentialStorage
                            self.publish()
                        }
                    }
                }
            } catch {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.validationGeneration == id else { return }
                    self.state.validating = false
                    self.state.validationError = .credentialStorage
                    self.publish(); completion(false)
                }
            }
        }
    }
    func tick() {
        guard running, !suspended else { return }
        let period = APICostPeriod.month(containing: now())
        if period != state.period {
            invalidateRequest()
            state.period = period; state.snapshot = nil
            nextAutomatic = .distantPast
        }
        if state.visible, !state.refreshing, state.error?.requiresRepair != true, now() >= nextAutomatic {
            refresh(manual: false)
        } else { publish() }
    }
    func refresh(manual: Bool = true) {
        guard running, !suspended, state.visible, !state.refreshing, state.error?.requiresRepair != true else { publish(); return }
        let date = now()
        guard date >= rateLimitedUntil, lastAttempt.map({ date.timeIntervalSince($0) >= 30 }) ?? true else { publish(); return }
        let period = APICostPeriod.month(containing: date)
        if state.period != period { state.period = period; state.snapshot = nil }
        guard Int64(date.timeIntervalSince1970) > Int64(period.start.timeIntervalSince1970) else { publish(); return }
        state.refreshing = true
        let id = generation
        publish()
        guard id == generation else { return }
        vaultQueue.async { [weak self, vault] in
            guard DispatchQueue.main.sync(execute: { self?.generation == id }) else { return }
            let key = try? vault.read()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == id, self.running, !self.suspended, self.state.visible else { return }
                guard let key else {
                    self.state.refreshing = false
                    self.state.error = .credentialStorage
                    self.publish()
                    return
                }
                guard period == APICostPeriod.month(containing: self.now()) else { self.tick(); return }
                self.fetch(key: key, period: period, date: date, id: id)
            }
        }
    }

    private func fetch(key: String, period: APICostPeriod, date: Date, id: UUID) {
        lastAttempt = now()
        refreshRequestCount += 1
        request = client.fetch(key: key, period: period, end: date) { [weak self] result in
            guard let self, self.running, id == self.generation, !self.suspended, self.state.visible else { return }
            self.request = nil; self.state.refreshing = false
            guard period == APICostPeriod.month(containing: self.now()) else { self.tick(); return }
            switch result {
            case .success(let snapshot):
                self.state.snapshot = snapshot; self.state.error = nil; self.failures = 0
                self.nextAutomatic = self.now().addingTimeInterval(900)
            case .failure(let error):
                self.state.error = error; self.failures += 1
                let delay: TimeInterval = self.failures == 1 ? 60 : self.failures == 2 ? 300 : 900
                self.nextAutomatic = self.now().addingTimeInterval(delay)
                if case .rateLimited(let until) = error {
                    self.rateLimitedUntil = max(until ?? self.nextAutomatic, self.now().addingTimeInterval(30))
                    self.nextAutomatic = max(self.nextAutomatic, self.rateLimitedUntil)
                }
            }
            self.publish()
        }
    }
    private func invalidateRequest() {
        generation = UUID(); request?.cancel(); request = nil; state.refreshing = false
    }
    private func publish() {
        updateTimer()
        state.isStale = state.snapshot.map { now().timeIntervalSince($0.fetchedAt) > 1800 } ?? false
        state.canRefresh = running && !suspended && state.visible && !state.refreshing && state.error?.requiresRepair != true
            && now() >= rateLimitedUntil && (lastAttempt.map { now().timeIntervalSince($0) >= 30 } ?? true)
        onChange?(state)
    }
}
