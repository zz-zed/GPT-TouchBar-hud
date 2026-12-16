import Foundation
import Darwin
import SQLite3
#if !TASK_ENGINE_BENCHMARK
import HookCore
#endif

private struct ProcessSample {
    let time: Double
    let userCPU: Double
    let systemCPU: Double
    let residentBytes: UInt64
    let peakResidentBytes: Int64
    static func capture() -> ProcessSample {
        var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return ProcessSample(time: ProcessInfo.processInfo.systemUptime,
            userCPU: Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6,
            systemCPU: Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6,
            residentBytes: status == KERN_SUCCESS ? info.resident_size : 0,
            peakResidentBytes: Int64(usage.ru_maxrss))
    }
    func delta(to end: ProcessSample, sampledPeak: UInt64) -> [String: Any] {
        let elapsed = end.time - time, cpu = end.userCPU - userCPU + end.systemCPU - systemCPU
        return ["wall_seconds": elapsed, "user_cpu_seconds": end.userCPU - userCPU,
                "system_cpu_seconds": end.systemCPU - systemCPU, "cpu_percent_of_one_core": cpu / elapsed * 100,
                "resident_start_bytes": residentBytes, "resident_end_bytes": end.residentBytes,
                "sampled_peak_resident_bytes": sampledPeak, "process_peak_resident_bytes": end.peakResidentBytes]
    }
}

#if CURRENT_ENGINE
private final class BenchmarkSink: TaskObservationSink {
    private let lock = NSLock()
    private var maximumBacklog: UInt64 = 0
    private var bytesRead: Int = 0
    private var maximumFetched: UInt64 = 0
    func record(_ event: TaskObservation) {
        guard case .read(_, _, _, let boundary) = event else { return }
        lock.lock(); defer { lock.unlock() }
        maximumBacklog = max(maximumBacklog, boundary.backlogBytes)
        bytesRead += boundary.bytesRead; maximumFetched = max(maximumFetched, boundary.fetched)
    }
    func reset() { lock.lock(); maximumBacklog = 0; bytesRead = 0; maximumFetched = 0; lock.unlock() }
    func values() -> (UInt64, Int, UInt64) {
        lock.lock(); defer { lock.unlock() }; return (maximumBacklog, bytesRead, maximumFetched)
    }
}
#endif

private final class BenchmarkFixture {
    let home = URL(fileURLWithPath: "/private/tmp/hud-benchmark-\(UUID().uuidString)")
    var database: OpaquePointer?
    let giantID = "benchmark-giant", otherID = "benchmark-other"
    init(ids: [String]? = nil, updatedAt: Date = Date()) throws {
        try FileManager.default.createDirectory(at: home.appendingPathComponent("sessions"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: home.path)
        guard sqlite3_open(home.appendingPathComponent("state_5.sqlite").path, &database) == SQLITE_OK else { throw HookFailure.io }
        try sql("CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT, archived INTEGER, source TEXT, updated_at INTEGER)")
        for id in ids ?? [giantID, otherID] {
            let data = try JSONSerialization.data(withJSONObject: ["type": "session_meta", "payload": ["id": id, "source": "cli"]]) + Data([10])
            try data.write(to: path(id)); try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path(id).path)
            try sql("INSERT INTO threads VALUES ('\(id)', '\(path(id).path)', 0, 'cli', \(Int(updatedAt.timeIntervalSince1970)))")
        }
    }
    deinit { sqlite3_close(database); try? FileManager.default.removeItem(at: home) }
    func path(_ id: String) -> URL { home.appendingPathComponent("sessions/\(id).jsonl") }
    func sql(_ value: String) throws { guard sqlite3_exec(database, value, nil, nil, nil) == SQLITE_OK else { throw HookFailure.io } }
    func append(_ data: Data, id: String) throws {
        let handle = try FileHandle(forWritingTo: path(id)); defer { try? handle.close() }
        try handle.seekToEnd(); try handle.write(contentsOf: data)
    }
    func event(_ type: String, id: String, at date: Date = Date()) throws {
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let data = try JSONSerialization.data(withJSONObject: ["type": "event_msg", "timestamp": formatter.string(from: date),
            "payload": ["type": type, "turn_id": "turn-live"]]) + Data([10])
        try append(data, id: id)
    }
    func appendLargeOutput(bytes: Int) throws -> UInt64 {
        let prefix = Data("{\"type\":\"response_item\",\"payload\":{\"type\":\"function_call_output\",\"output\":\"".utf8)
        let suffix = Data("\"}}\n".utf8)
        let handle = try FileHandle(forWritingTo: path(giantID)); defer { try? handle.close() }
        try handle.seekToEnd(); try handle.write(contentsOf: prefix)
        let chunk = Data(repeating: 120, count: 64 * 1024)
        var remaining = bytes - prefix.count - suffix.count
        while remaining > 0 {
            let amount = min(chunk.count, remaining)
            try handle.write(contentsOf: chunk.prefix(amount)); remaining -= amount
        }
        try handle.write(contentsOf: suffix)
        return try handle.offset()
    }
}

#if !TASK_ENGINE_BENCHMARK
@main enum TaskReliabilityBenchmark {
    static func pump(_ duration: Double, tick: () -> Void = {}) {
        let end = ProcessInfo.processInfo.systemUptime + duration
        while ProcessInfo.processInfo.systemUptime < end {
            tick(); _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        tick()
    }
    static func wait(_ duration: Double, until predicate: () -> Bool) -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + duration
        while !predicate(), ProcessInfo.processInfo.systemUptime < end {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return predicate()
    }
    static func main() throws {
        let fixture = try BenchmarkFixture()
        #if CURRENT_ENGINE
        let implementation = "current"
        let sink = BenchmarkSink()
        let monitor = TaskStatusMonitor(home: fixture.home, sink: sink)
        var latestIDs: [String] = []
        var snapshotCount = 0
        var otherTerminal: Double?
        monitor.onSnapshot = { snapshot in
            latestIDs = snapshot.runningIDs.map(\.session).sorted(); snapshotCount += 1
            if snapshot.records[TaskIdentity(session: fixture.otherID)]?.phase == .completed && otherTerminal == nil {
                otherTerminal = ProcessInfo.processInfo.systemUptime
            }
        }
        #else
        let implementation = "baseline"
        let monitor = TaskStatusMonitor(home: fixture.home)
        var otherTerminal: Double?
        #endif
        var latest = TaskStatusSummary()
        var hasUpdate = false
        var stressStarted: Double?
        var trace: [[String: Any]] = []
        monitor.onUpdate = { summary in
            latest = summary; hasUpdate = true
            if let start = stressStarted {
                trace.append(["seconds": ProcessInfo.processInfo.systemUptime - start, "running_count": summary.runningCount,
                              "completed_count": summary.recentlyCompletedCount, "unknown_count": summary.unknownCount])
                #if !CURRENT_ENGINE
                if summary.recentlyCompletedCount > 0 && otherTerminal == nil { otherTerminal = ProcessInfo.processInfo.systemUptime }
                #endif
            }
        }
        monitor.start()
        let initialized = wait(4, until: { hasUpdate })
        // Matching, bounded idle windows include real production polling and checkpoint behavior.
        let idleStart = ProcessSample.capture(); var idlePeak = idleStart.residentBytes
        pump(3) { idlePeak = max(idlePeak, ProcessSample.capture().residentBytes) }
        let idleEnd = ProcessSample.capture()
        try fixture.event("task_started", id: fixture.giantID)
        try fixture.event("task_started", id: fixture.otherID)
        let bothActive = wait(5, until: { latest.runningCount == 2 })
        #if CURRENT_ENGINE
        let beforeIDs = latestIDs; sink.reset()
        #endif
        let writeStart = ProcessSample.capture()
        let expectedEOF = try fixture.appendLargeOutput(bytes: 16 * 1024 * 1024)
        try fixture.event("task_complete", id: fixture.otherID)
        let writeEnd = ProcessSample.capture()
        // The fixture writer streams64KiB blocks; it never allocates the16MiB body in memory.
        let stressStart = ProcessSample.capture(); stressStarted = stressStart.time
        var stressPeak = stressStart.residentBytes
        var drainLatency: Double?
        pump(8) {
            let sample = ProcessSample.capture(); stressPeak = max(stressPeak, sample.residentBytes)
            #if CURRENT_ENGINE
            if drainLatency == nil, sink.values().2 >= expectedEOF { drainLatency = sample.time - stressStart.time }
            #endif
        }
        let stressEnd = ProcessSample.capture()
        let remainingCountCorrect = latest.runningCount == 1
        var result: [String: Any] = [
            "schema": 1, "implementation": implementation, "fixture": "two explicit live starts; one exact16MiB JSON tool-output line; other task completes",
            "measurement_scope": "whole benchmark process including runtime, aggregate sink,20ms RSS sampler; fixture write measured separately",
            "configured_idle_seconds": 3, "configured_stress_seconds": 8, "tool_output_bytes": 16 * 1024 * 1024,
            "initialized": initialized, "both_active_before_stress": bothActive,
            "expected_remaining_ids": [fixture.giantID], "observed_remaining_count": latest.runningCount,
            "remaining_count_correct": remainingCountCorrect, "other_terminal_observed": otherTerminal != nil,
            "other_terminal_latency_seconds": otherTerminal.map { max(0, $0 - stressStart.time) } as Any? ?? NSNull(),
            "idle": idleStart.delta(to: idleEnd, sampledPeak: idlePeak),
            "fixture_write": writeStart.delta(to: writeEnd, sampledPeak: writeEnd.residentBytes),
            "stress": stressStart.delta(to: stressEnd, sampledPeak: stressPeak), "display_trace": trace,
            "not_measured": ["long-term energy", "real desktop tasks", "Intel hardware", "whole-file tamper resistance"]
        ]
        #if CURRENT_ENGINE
        let sinkValues = sink.values()
        result["observed_before_ids"] = beforeIDs; result["observed_remaining_ids"] = latestIDs
        result["remaining_identity_set_correct"] = latestIDs == [fixture.giantID]
        result["max_backlog_bytes"] = sinkValues.0; result["production_bytes_read"] = sinkValues.1
        result["giant_file_drain_latency_seconds"] = drainLatency as Any? ?? NSNull()
        result["delivered_snapshot_count"] = snapshotCount
        let fair = otherTerminal.map { terminal in drainLatency.map { terminal - stressStart.time < $0 } ?? false } ?? false
        result["other_completes_before_giant_drains"] = fair
        result["expected_behavior"] = "identity preserved and independent terminal delivered during backlog"
        let valid = initialized && bothActive && latestIDs == [fixture.giantID] && otherTerminal != nil && drainLatency != nil && fair
        #else
        result["observed_before_ids"] = NSNull(); result["observed_remaining_ids"] = NSNull()
        result["remaining_identity_set_correct"] = NSNull(); result["max_backlog_bytes"] = NSNull()
        result["production_bytes_read"] = NSNull(); result["giant_file_drain_latency_seconds"] = NSNull()
        result["expected_behavior"] = "known baseline defect may drop the giant-output task; baseline correctness failure is reported, not redefined as success"
        let valid = initialized && bothActive && otherTerminal != nil
        #endif
        monitor.stop(); pump(0.15)
        let output = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        FileHandle.standardOutput.write(output); FileHandle.standardOutput.write(Data([10]))
        if !valid { exit(1) }
    }
}
#else
// Compile alongside HookCore/*.swift with -O -D TASK_ENGINE_BENCHMARK.
// Compile the same harness with -D TASK_ENGINE_BASELINE for the fixed 1 s / 50 ms scheduler.
// One scenario per process for independent peak RSS. The clock advances in 50 ms ticks.
// CPU is actual process time spent in the engine, not an estimate of the resident app's load.
@main enum TaskEngineBenchmark {
    enum Scenario: String { case idle, single, multiple, backlog, index }
    static func main() {
        do { try run() }
        catch {
            let category = (error as? HookFailure).map { String(describing: $0) } ?? "fixture"
            FileHandle.standardError.write(Data("Task engine benchmark failed (\(category)).\n".utf8))
            exit(1)
        }
    }
    static func run() throws {
        let args = CommandLine.arguments
        guard args.count == 3, let scenario = Scenario(rawValue: args[1]),
              let mode = TaskSourceMode(rawValue: args[2]) else { throw HookFailure.malformed }
        let epoch = Date(timeIntervalSince1970: 1_750_000_000)
        let active = scenario == .idle ? [] : (0..<(scenario == .multiple ? 8 : 1)).map { "live-\($0)" }
        let history = (0..<(scenario == .index ? 384 : 2)).map { String(format: "history-%03d", $0) }
        let fixture = try BenchmarkFixture(ids: history + active, updatedAt: epoch.addingTimeInterval(-600))
        try fixture.sql("UPDATE threads SET updated_at=\(Int(epoch.timeIntervalSince1970)) WHERE id LIKE 'live-%'")
        if scenario == .backlog {
            let block = Data(("{\"type\":\"response_item\",\"payload\":\"" + String(repeating: "x", count: 4096) + "\"}\n").utf8)
            for _ in 0..<1024 { try fixture.append(block, id: history[0]) }
        }
        let url = fixture.home.appendingPathComponent("state/checkpoint.json")
        let engine = TaskActivityEngine(home: fixture.home, checkpointURL: url, sourceMode: mode)
        engine.begin(now: epoch, generation: 1)
        var previousInode: ino_t?, replacements = 0, written: Int64 = 0
        var polls = 0, read = 0, cpu = 0.0, wall = 0.0, nextPoll = 0
        var completions = Set<String>(), latest = Set<TaskIdentity>()
        var completedAt: Int?, startedAt: Int?
        let terminal = 175 * 20 + 5
        for tick in 0...3600 {
            let now = epoch.addingTimeInterval(Double(tick) / 20)
            if tick == 0 || tick == terminal || (tick < terminal && tick % 60 == 0) {
                for id in active where tick != terminal || id == active.first {
                    let kind = tick == 0 ? "task_started" : (tick == terminal ? "task_complete" : "item_completed")
                    try fixture.event(kind, id: id, at: now)
                    if mode == .hooks, tick == 0 || tick == terminal {
                        engine.receiveHint(HookEvent(kind: tick == 0 ? .submitted : .stop, session: id,
                            turn: "turn-live"), now: now, generation: 1)
                        nextPoll = tick
                    }
                }
            }
            guard tick >= nextPoll else { continue }
            let before = ProcessSample.capture()
            let snapshot = engine.poll(now: now, generation: 1)
            let after = ProcessSample.capture()
            cpu += after.userCPU - before.userCPU + after.systemCPU - before.systemCPU
            wall += after.time - before.time
            polls += 1; read += snapshot.bytesRead
            if snapshot.activity.coverage.gaps.contains(.restart) || snapshot.discoveryFailed || snapshot.readFailureCount > 0 {
                var reason = snapshot.discoveryFailed ? "discovery" : (snapshot.readFailureCount > 0 ? "journal" : "checkpoint")
                #if !TASK_ENGINE_BASELINE
                if let category = engine.inventory.lastDiscoveryFailure { reason += " " + category.rawValue }
                #endif
                let message = "\(scenario.rawValue) \(mode.rawValue) tick \(tick) failed at \(reason).\n"
                FileHandle.standardError.write(Data(message.utf8))
                throw HookFailure.io
            }
            guard snapshot.recentCompletions.count <= 1 else { throw HookFailure.changed }
            latest = snapshot.runningIDs
            if startedAt == nil, !active.isEmpty, latest.count == active.count { startedAt = tick }
            if completedAt == nil, !snapshot.recentCompletions.isEmpty { completedAt = tick }
            completions.formUnion(snapshot.recentCompletions.map(\.id))
            var info = stat()
            if lstat(url.path, &info) == 0, previousInode != info.st_ino {
                previousInode = info.st_ino; replacements += 1; written += info.st_size
            }
            #if TASK_ENGINE_BASELINE
            nextPoll = tick + (snapshot.hasBacklog ? 1 : 20)
            #else
            nextPoll = tick + max(1, Int((engine.nextPollDelay * 20).rounded()))
            #endif
        }
        let expected = Set(active.dropFirst().map { TaskIdentity(session: $0) })
        let sourceBytes = try (history + active).reduce(0) { total, id in
            total + (try fixture.path(id).resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }
        guard latest == expected, read == sourceBytes, completions.count == min(1, active.count),
              active.isEmpty || startedAt != nil else { throw HookFailure.changed }
        // The original engine encodes exactly once per successful replacement.
        // Reject any failed poll above and verify the counter independently when available.
        #if !TASK_ENGINE_BASELINE
        guard engine.checkpoints.store?.encodingCount == replacements else { throw HookFailure.changed }
        #endif
        let values: [String: Any] = [
            "scenario": scenario.rawValue, "mode": mode.rawValue, "simulated_seconds": 180,
            "polls": polls, "read_bytes": read, "replacements": replacements,
            "encodings": replacements, "logical_write_bytes": written,
            "engine_cpu_seconds": cpu, "engine_wall_seconds": wall,
            "peak_process_rss_bytes": ProcessSample.capture().peakResidentBytes,
            "start_seconds": startedAt.map { Double($0) / 20 } as Any? ?? NSNull(),
            "completion_seconds": completedAt.map { Double($0 - terminal) / 20 } as Any? ?? NSNull(),
            "completed": completions.count, "remaining": latest.count
        ]
        let data = try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys])
        FileHandle.standardOutput.write(data + Data([10]))
    }
}
#endif
