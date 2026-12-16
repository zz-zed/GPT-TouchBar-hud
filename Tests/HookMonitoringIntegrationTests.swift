import AppKit
import HookCore

@main enum HookMonitoringIntegrationTests {
    static func main() throws {
        let suite = "hud-hooks-isolation-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = URL(fileURLWithPath: "/private/tmp/hud-ui-\(UUID().uuidString)")
        try HookPaths.ensurePrivateDirectory(directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Constructing the settings entry must not create a config, install a helper, or enable it.
        _ = NSApplication.shared
        let ui = HookExperimentPreferencesController(target: directory.appendingPathComponent("hooks.json"),
              helper: directory.appendingPathComponent("HookEmitter"), directory: directory.appendingPathComponent("ipc"), defaults: defaults)
        precondition(ui.window != nil)
        precondition(!defaults.bool(forKey: "hookTaskMonitoringEnabled"))
        precondition(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("hooks.json").path))
        precondition(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("HookEmitter").path))
        // Hiding the task display must keep the preference. Explicitly disabling
        // the experiment switches mode but leaves files for separately reviewed cleanup.
        let target = directory.appendingPathComponent("hooks.json")
        let helper = directory.appendingPathComponent("HookEmitter")
        let config = Data("{\"hooks\":{}}".utf8), executable = Data("fixture".utf8)
        try HookPaths.atomicWrite(config, to: target)
        try HookPaths.atomicWrite(executable, to: helper)
        defaults.set(true, forKey: "hookTaskMonitoringEnabled")
        let enabledUI = HookExperimentPreferencesController(target: target, helper: helper,
            directory: directory.appendingPathComponent("ipc"), defaults: defaults)
        var changes: [Bool] = []
        enabledUI.onModeChange = { changes.append($0) }
        let hooks = HookConnectionController(directory: directory.appendingPathComponent("ipc"), home: directory)
        let coordinator = TaskMonitoringCoordinator(legacy: TaskStatusMonitor(home: directory), hooks: hooks)
        var updates: [TaskStatusSummary?] = []
        coordinator.onUpdate = { updates.append($0) }
        coordinator.start(displayEnabled: true, experimental: true)
        precondition(updates.last??.activity != nil && updates.last??.badge == "—")
        coordinator.start(displayEnabled: false, experimental: true)
        precondition(updates.last! == nil)
        precondition(defaults.bool(forKey: "hookTaskMonitoringEnabled") && changes.isEmpty)
        let stack = enabledUI.window?.contentView?.subviews.compactMap { $0 as? NSStackView }.first
        guard let toggle = stack?.arrangedSubviews.first as? NSButton else {
            preconditionFailure("Missing experiment switch")
        }
        precondition(toggle.state == .on)
        toggle.performClick(nil)
        precondition(changes == [false] && !defaults.bool(forKey: "hookTaskMonitoringEnabled"))
        let retainedConfig = try Data(contentsOf: target), retainedHelper = try Data(contentsOf: helper)
        precondition(retainedConfig == config && retainedHelper == executable)
        coordinator.start(displayEnabled: false, experimental: false)
        precondition(updates.last! == nil)
        let count = updates.count
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        precondition(updates.count == count, "Old Hook callbacks escaped after disable")
        coordinator.start(displayEnabled: true, experimental: false)
        precondition(updates.last??.activity == nil
                     && updates.last??.legacyHealth == .unavailable(.starting)
                     && updates.last??.unknownCount == 1
                     && updates.last??.isIdle == true
                     && updates.last??.badge.isEmpty == true)
        coordinator.start(displayEnabled: true, experimental: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        precondition(updates.last??.activity != nil, "Legacy callback replaced Hook snapshot")
        coordinator.stop()
        print("PASS: default-off settings, no installation on open, explicit unready/disabled states, generation-isolated mode switching")
    }
}
