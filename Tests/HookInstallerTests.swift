import Foundation
import HookCore
import Darwin

@main enum HookInstallerTests {
    static func main() throws {
        precondition(CommandLine.arguments.count == 3)
        let original = URL(fileURLWithPath: CommandLine.arguments[1]), replacement = URL(fileURLWithPath: CommandLine.arguments[2])
        let root = URL(fileURLWithPath: "/private/tmp/hud-installer-\(UUID().uuidString)")
        try HookPaths.ensurePrivateDirectory(root); defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("App/Hooks/HookEmitter")
        try HookHelperInstaller.verify(original); try HookHelperInstaller.verify(replacement)
        let originalData = try Data(contentsOf: original)
        let first = try HookHelperInstaller.install(bundledHelper: original, destination: destination)
        precondition(first.previousDigest == nil)
        let second = try HookHelperInstaller.install(bundledHelper: replacement, destination: destination)
        precondition(second.previousDigest == first.installedDigest && second.installedDigest != first.installedDigest)
        let repeated = try HookHelperInstaller.install(bundledHelper: replacement, destination: destination)
        precondition(repeated.previousDigest == first.installedDigest, "Idempotent enable lost rollback")
        try HookHelperInstaller.rollback(destination: destination)
        let restored = try Data(contentsOf: destination)
        precondition(restored == originalData)
        var info = stat(); precondition(lstat(destination.path, &info) == 0 && info.st_mode & 0o777 == 0o700)
        try verifyFailedUpgrade(root: root, destination: destination, originalData: originalData,
                                replacement: replacement, expected: second)
        try HookPaths.atomicWrite(Data("user edit".utf8), to: destination, mode: 0o700)
        do { try HookHelperInstaller.uninstall(destination: destination); preconditionFailure("Changed file was deleted") }
        catch { /* Expected ownership mismatch. */ }
        precondition(FileManager.default.fileExists(atPath: destination.path))
        try HookPaths.atomicWrite(originalData, to: destination, mode: 0o700)
        try HookHelperInstaller.uninstall(destination: destination)
        precondition(!FileManager.default.fileExists(atPath: destination.path))
        print("PASS: signed helper install/upgrade/idempotency/rollback/permissions/exact-owned uninstall in temporary directories")
    }

    private static func verifyFailedUpgrade(root: URL, destination: URL, originalData: Data,
                                            replacement: URL, expected: HookInstallationReceipt) throws {
        let directory = root.appendingPathComponent("ipc")
        let socket = directory.appendingPathComponent("events.sock")
        // A valid component whose timestamped backup exceeds NAME_MAX forces a
        // deterministic backup failure after installing the signed upgrade.
        let target = root.appendingPathComponent(String(repeating: "c", count: 220) + ".json")
        let original = Data("{}".utf8), edited = Data("{\"edited\":true}".utf8)
        try HookPaths.atomicWrite(original, to: target)
        let plan = try HookConfiguration.plan(target: target, helper: destination, socket: socket)
        func failed() throws -> HookApplyFailure {
            do {
                _ = try HookHelperInstaller.applyReviewed(plan, bundledHelper: replacement,
                    destination: destination, directory: directory)
                preconditionFailure("Unexpected successful backup")
            } catch let error as HookApplyFailure { return error }
        }
        let failure = try failed()
        precondition(failure.canRestore && failure.currentDigest == expected.installedDigest)
        let idempotent = try failed()
        precondition(!idempotent.canRestore, "Retry must not claim a previous upgrade")
        let replacementData = try Data(contentsOf: replacement)
        try HookPaths.atomicWrite(edited, to: target)
        do { _ = try failure.restore(); preconditionFailure("Concurrent configuration edit ignored") }
        catch HookFailure.changed {}
        let kept = try Data(contentsOf: target), installed = try Data(contentsOf: destination)
        precondition(kept == edited && installed == replacementData)
        try HookPaths.atomicWrite(original, to: target)
        let previous = destination.deletingLastPathComponent().appendingPathComponent("HookEmitter.previous")
        try HookPaths.atomicWrite(replacementData, to: previous, mode: 0o700)
        do { _ = try failure.restore(); preconditionFailure("Changed backup accepted") }
        catch HookFailure.changed {}
        try HookPaths.atomicWrite(originalData, to: previous, mode: 0o700)
        let digest = try failure.restore()
        let restored = try Data(contentsOf: destination)
        precondition(restored == originalData && digest == expected.previousDigest)

        let normalTarget = root.appendingPathComponent("hooks.json")
        let install = try HookConfiguration.plan(target: normalTarget, helper: destination, socket: socket)
        _ = try HookHelperInstaller.applyReviewed(install, bundledHelper: replacement,
            destination: destination, directory: directory)
        let cleanup = try HookConfiguration.plan(target: normalTarget, helper: destination, socket: socket, removing: true)
        _ = try HookHelperInstaller.applyReviewed(cleanup, bundledHelper: replacement,
            destination: destination, directory: directory)
        let cleaned = try Data(contentsOf: normalTarget), retained = try Data(contentsOf: destination)
        precondition(cleaned == cleanup.proposed && retained == replacementData)
        try HookHelperInstaller.rollback(destination: destination)
    }
}
