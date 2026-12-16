import Foundation
import Security
import CryptoKit
import Darwin

public struct HookInstallationReceipt: Codable, Equatable {
    public let installedDigest: String
    public let previousDigest: String?
}

/// Recovery is tied to the reviewed configuration and the exact upgrade that
/// failed. A fresh install or idempotent retry must not undo an earlier upgrade.
public struct HookApplyFailure: Error {
    public let currentDigest: String?
    public let backup: URL?
    fileprivate let plan: HookConfigurationPlan
    fileprivate let destination: URL
    fileprivate let upgrade: HookInstallationReceipt?
    public var canRestore: Bool { upgrade != nil }

    /// Only restore an unchanged helper and, when needed, the verified original
    /// configuration. Never remove a new configuration or replace later edits.
    public func restore() throws -> String {
        guard let upgrade, let previous = upgrade.previousDigest else { throw HookFailure.changed }
        try HookHelperInstaller.rollback(destination: destination, expected: upgrade) {
            if let backup {
                guard let original = plan.original,
                      try HookPaths.read(backup, maximum: HookConfiguration.maximumBytes, privateOnly: true) == original
                else { throw HookFailure.changed }
            }
            let current = try HookConfiguration.readOptional(plan.target)
            if current != plan.original {
                guard let backup, current == plan.proposed else { throw HookFailure.changed }
                try HookConfiguration.rollback(plan, backup: backup)
            }
            guard try HookConfiguration.readOptional(plan.target) == plan.original else { throw HookFailure.changed }
        }
        return previous
    }
}

/// Called only after a user accepts the concrete config plan. The build never installs this helper.
public enum HookHelperInstaller {
    public static let signingIdentifier = "com.gpt-touchbar-hud.hook-emitter"
    private static let maximumBytes = 32 * 1024 * 1024
    public static func verify(_ url: URL) throws {
        let fd = try HookPaths.openRegular(url, maximum: maximumBytes, allowRootOwner: true); close(fd)
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate), nil) == errSecSuccess else { throw HookFailure.permission }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let fields = info as? [String: Any], fields[kSecCodeInfoIdentifier as String] as? String == signingIdentifier else { throw HookFailure.permission }
    }
    private static func verifiedDigest(_ url: URL) throws -> String {
        try verify(url)
        return digest(try HookPaths.read(url, maximum: maximumBytes))
    }

    public static func applyReviewed(_ plan: HookConfigurationPlan, bundledHelper: URL,
                                     destination: URL, directory: URL) throws -> URL? {
        var backup: URL?
        var upgrade: HookInstallationReceipt?
        do {
            let command = try HookConfiguration.command(helper: destination,
                socket: directory.appendingPathComponent("events.sock"))
            guard command == plan.ownedCommand,
                  try HookConfiguration.readOptional(plan.target) == plan.original else { throw HookFailure.changed }
            if !plan.removing {
                try HookPaths.ensurePrivateDirectory(directory)
                let before = try? verifiedDigest(destination)
                let receipt = try install(bundledHelper: bundledHelper, destination: destination)
                if let before, before != receipt.installedDigest, before == receipt.previousDigest {
                    upgrade = receipt
                }
            }
            return try HookConfiguration.apply(plan) { backup = $0 }
        } catch {
            let current = try? verifiedDigest(destination)
            if current != upgrade?.installedDigest { upgrade = nil }
            do {
                let data = try HookConfiguration.readOptional(plan.target)
                if data != plan.original && (data != plan.proposed || backup == nil) { upgrade = nil }
            } catch { upgrade = nil }
            throw HookApplyFailure(currentDigest: current, backup: backup, plan: plan,
                                   destination: destination, upgrade: upgrade)
        }
    }

    public static func install(bundledHelper: URL, destination: URL = HookPaths.stableHelper) throws -> HookInstallationReceipt {
        try verify(bundledHelper)
        let bytes = try HookPaths.read(bundledHelper, maximum: maximumBytes, allowRootOwner: true)
        let directory = destination.deletingLastPathComponent()
        // The common Library/Application Support parent already exists; only create our two dirs.
        try HookPaths.ensurePrivateDirectory(directory.deletingLastPathComponent())
        try HookPaths.ensurePrivateDirectory(directory)
        let receiptURL = directory.appendingPathComponent("installation.json")
        var previousDigest: String?
        if FileManager.default.fileExists(atPath: destination.path) {
            try verify(destination)
            let old = try HookPaths.read(destination, maximum: maximumBytes)
            if digest(old) == digest(bytes),
               let saved = try? JSONDecoder().decode(HookInstallationReceipt.self, from: HookPaths.read(receiptURL, maximum: 4096, privateOnly: true)),
               saved.installedDigest == digest(bytes) {
                return saved // Idempotent enable must preserve the previous-version rollback receipt.
            }
            if digest(old) != digest(bytes) {
                try HookPaths.atomicWrite(old, to: directory.appendingPathComponent("HookEmitter.previous"), mode: 0o700)
                previousDigest = digest(old)
            }
        }
        try HookPaths.atomicWrite(bytes, to: destination, mode: 0o700)
        try verify(destination)
        guard try HookPaths.read(destination, maximum: maximumBytes) == bytes else { throw HookFailure.io }
        let receipt = HookInstallationReceipt(installedDigest: digest(bytes), previousDigest: previousDigest)
        try HookPaths.atomicWrite(JSONEncoder().encode(receipt), to: receiptURL)
        return receipt
    }
    public static func rollback(destination: URL = HookPaths.stableHelper) throws {
        try rollback(destination: destination, expected: nil, beforeReplace: {})
    }
    fileprivate static func rollback(destination: URL, expected: HookInstallationReceipt?,
                                     beforeReplace: () throws -> Void) throws {
        let directory = destination.deletingLastPathComponent()
        let receiptURL = directory.appendingPathComponent("installation.json")
        let receiptData = try HookPaths.read(receiptURL, maximum: 4096, privateOnly: true)
        let receipt = try JSONDecoder().decode(HookInstallationReceipt.self, from: receiptData)
        guard expected == nil || expected == receipt,
              try verifiedDigest(destination) == receipt.installedDigest,
              let previous = receipt.previousDigest else { throw HookFailure.changed }
        let previousURL = directory.appendingPathComponent("HookEmitter.previous")
        try verify(previousURL)
        let data = try HookPaths.read(previousURL, maximum: maximumBytes)
        guard digest(data) == previous else { throw HookFailure.changed }
        try beforeReplace()
        guard try HookPaths.read(receiptURL, maximum: 4096, privateOnly: true) == receiptData,
              digest(try HookPaths.read(destination, maximum: maximumBytes)) == receipt.installedDigest else { throw HookFailure.changed }
        try HookPaths.atomicWrite(data, to: destination, mode: 0o700)
        guard try verifiedDigest(destination) == previous else { throw HookFailure.changed }
        try HookPaths.atomicWrite(JSONEncoder().encode(HookInstallationReceipt(installedDigest: previous, previousDigest: nil)), to: directory.appendingPathComponent("installation.json"))
    }
    /// Config cleanup is separate. Remove only an unchanged executable belonging to this receipt.
    public static func uninstall(destination: URL = HookPaths.stableHelper) throws {
        let directory = destination.deletingLastPathComponent()
        let receipt = try JSONDecoder().decode(HookInstallationReceipt.self, from: HookPaths.read(directory.appendingPathComponent("installation.json"), maximum: 4096, privateOnly: true))
        guard digest(try HookPaths.read(destination, maximum: maximumBytes)) == receipt.installedDigest else { throw HookFailure.changed }
        let parent = try HookPaths.openDirectory(directory, privateOnly: true); defer { close(parent) }
        guard unlinkat(parent, destination.lastPathComponent, 0) == 0 else { throw HookFailure.io }
        // Keep config backups/previous helper/receipt for explicit review; never delete a user directory.
    }
    private static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}
