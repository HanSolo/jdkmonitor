import Foundation
import AppKit
import Observation

/// Result of a user action that opens an output window.
nonisolated struct ActionOutput: Sendable {
    var text: String
    /// File the action produced (heap dump, JFR) -> enables "Open With" in the window.
    var openPath: String? = nil
}

/// An active GC log. For containers the log lives inside the container until it is stopped.
nonisolated struct GCLogInfo: Sendable {
    let fileName: String
    /// Local logs: the file itself.
    let hostURL: URL?
    /// Docker logs: path inside the container.
    let containerPath: String?
}

@MainActor @Observable
final class JVMMonitor {
    // All dictionaries are keyed by JVMInfo.id (PIDs repeat across containers).
    private(set) var jvms: [JVMInfo] = []
    private(set) var history: [String: [HeapSample]] = [:]
    private(set) var processHistory: [String: [ProcessSample]] = [:]
    private(set) var details: [String: JVMDetails] = [:]
    private(set) var activeAlerts: [String: Set<AlertKind>] = [:]
    /// Active GC logs (started via VM.log).
    private(set) var gcLogs: [String: GCLogInfo] = [:]
    private(set) var error: String?
    /// Error from a user action (dump, GC log); stays until dismissed.
    private(set) var actionError: String?
    /// Why no container JVMs are shown, e.g. "Cannot connect to the Docker daemon".
    private(set) var dockerNote: String?
    private(set) var hasLoaded = false
    private(set) var jdkPath: String?

    private var localHome: URL?
    private var dockerURL: URL?
    private var dockerLookedUp = false
    private var dockerJVMs: [JVMInfo] = []
    private var containersWithoutJDK: Set<String> = []
    private var dockerTick = 0
    private var dockerStatsRunning = false
    private var dockerDiscoveryRunning = false

    private var loop: Task<Void, Never>?
    private var sampleLoop: Task<Void, Never>?
    private var detailsFailed: Set<String> = []
    private var lastProcess: [String: (cpuNanos: UInt64, date: Date)] = [:]
    private var tick = 0
    private var deadlockCheckRunning = false

    private let maxSamples = 120
    /// Number of samples (about 30 s at a 2 s interval) used for the alert rules.
    private let alertWindow = 15

    init() {
        // Two independent loops: scanning decides WHICH JVMs exist, sampling collects heap
        // data and details. A JVM that answers slowly (or not at all) can therefore delay
        // its own charts, but never keep a closed JVM in the list.
        loop = Task { [weak self] in
            if self?.alertsEnabled == true { await Alerts.requestAuthorization() }
            while !Task.isCancelled {
                await self?.scan()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        sampleLoop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sample()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    // MARK: - Settings

    private var alertsEnabled: Bool {
        UserDefaults.standard.object(forKey: "alertsEnabled") as? Bool ?? true
    }

    private var deadlockCheckEnabled: Bool {
        UserDefaults.standard.object(forKey: "deadlockCheck") as? Bool ?? true
    }

    private var dockerEnabled: Bool {
        UserDefaults.standard.object(forKey: "dockerEnabled") as? Bool ?? true
    }

    // MARK: - Refresh

    /// Local JDK (retried until found) and Docker CLI (looked up once; nil if not installed).
    private func resolveTools() async throws -> JDKTools {
        if localHome == nil { localHome = await JDKTools.locateLocalHome() }
        if !dockerLookedUp {
            dockerURL = await DockerLocator.find()
            dockerLookedUp = true
        }
        let docker = dockerEnabled ? dockerURL : nil
        guard localHome != nil || docker != nil else { throw JVMBarError.noJDK }
        if jdkPath != localHome?.path { jdkPath = localHome?.path }
        return JDKTools(home: localHome, docker: docker)
    }

    /// Finds the running JVMs (local `jcmd -l` plus the cached Docker result) and
    /// forgets everything about JVMs that are gone. Only quick calls, all with timeouts.
    private func scan() async {
        do {
            let tools = try await resolveTools()

            var found: [JVMInfo] = []
            var localError: Error?
            if tools.home != nil {
                do { found = try await tools.listLocalJVMs() } catch { localError = error }
            }
            updateDockerDiscovery(tools)
            found += dockerJVMs
            if let localError, tools.docker == nil { throw localError }

            jvms = found
            error = nil

            let alive = Set(found.map(\.id))
            history = history.filter { alive.contains($0.key) }
            processHistory = processHistory.filter { alive.contains($0.key) }
            details = details.filter { alive.contains($0.key) }
            detailsFailed = detailsFailed.intersection(alive)
            gcLogs = gcLogs.filter { alive.contains($0.key) }
            lastProcess = lastProcess.filter { alive.contains($0.key) }
            activeAlerts = activeAlerts.filter { alive.contains($0.key) }
        } catch {
            self.error = error.localizedDescription
        }
        hasLoaded = true
    }

    /// Heap samples, static details, process stats and alerts for the JVMs found by `scan()`.
    private func sample() async {
        let found = jvms
        guard !found.isEmpty, let tools = try? await resolveTools() else { return }

        // Heap samples (every round).
        var samples: [String: HeapSample] = [:]
        await withTaskGroup(of: (String, HeapSample?).self) { group in
            for jvm in found {
                group.addTask { (jvm.id, try? await tools.heapSample(jvm)) }
            }
            for await (id, value) in group {
                if let value { samples[id] = value }
            }
        }

        // Static details (once per JVM).
        let missing = found.filter { details[$0.id] == nil && !detailsFailed.contains($0.id) }
        var fetched: [String: JVMDetails] = [:]
        var failed: [String] = []
        if !missing.isEmpty {
            await withTaskGroup(of: (String, JVMDetails?).self) { group in
                for jvm in missing {
                    group.addTask { (jvm.id, try? await tools.details(jvm)) }
                }
                for await (id, result) in group {
                    if let result { fetched[id] = result } else { failed.append(id) }
                }
            }
        }

        // JVMs may have been closed while sampling: only keep data for those still listed.
        let alive = Set(jvms.map(\.id))
        for (id, value) in samples where alive.contains(id) {
            history[id, default: []].append(value)
            if history[id]!.count > maxSamples { history[id]!.removeFirst() }
        }
        for (id, detail) in fetched where alive.contains(id) { details[id] = detail }
        detailsFailed.formUnion(failed.filter { alive.contains($0) })

        let current = found.filter { alive.contains($0.id) }
        recordProcessStats(for: current.filter { !$0.isDocker })
        evaluateAlerts(for: current)
        scheduleDeadlockCheck(for: current, tools: tools)
        scheduleDockerStats(tools)
    }

    // MARK: - Docker

    /// Container discovery costs one `docker exec` per container, so it runs every ~10 s,
    /// in the background: a slow or unreachable Docker daemon must not delay the refresh.
    private func updateDockerDiscovery(_ tools: JDKTools) {
        guard tools.docker != nil else {
            dockerJVMs = []
            dockerNote = nil
            return
        }
        dockerTick += 1
        guard dockerTick % 5 == 1, !dockerDiscoveryRunning else { return }

        dockerDiscoveryRunning = true
        let skipping = containersWithoutJDK
        Task {
            let result = await tools.discoverDocker(skipping: skipping)
            dockerNote = result.daemonError
            if result.daemonError == nil {
                dockerJVMs = result.jvms
                containersWithoutJDK = containersWithoutJDK.union(result.withoutJDK).intersection(result.containerIDs)
            } else {
                dockerJVMs = []
            }
            dockerDiscoveryRunning = false
        }
    }

    /// `docker stats` takes about a second, so it runs in the background every ~4 s.
    private func scheduleDockerStats(_ tools: JDKTools) {
        guard tools.docker != nil, dockerTick % 2 == 0, !dockerStatsRunning, !dockerJVMs.isEmpty else { return }
        dockerStatsRunning = true
        Task {
            let stats = await tools.dockerStats()
            let now = Date.now
            for jvm in dockerJVMs {
                guard let containerID = jvm.containerID, let stat = stats[containerID] else { continue }
                processHistory[jvm.id, default: []].append(
                    ProcessSample(date: now, cpuPercent: stat.cpuPercent, residentMB: stat.memoryMB)
                )
                if processHistory[jvm.id]!.count > maxSamples { processHistory[jvm.id]!.removeFirst() }
            }
            dockerStatsRunning = false
        }
    }

    // MARK: - Local process stats

    /// CPU (delta of CPU time over wall time) and resident memory, read natively.
    private func recordProcessStats(for local: [JVMInfo]) {
        let now = Date.now
        for jvm in local {
            guard let snapshot = ProcessStats.snapshot(pid: jvm.pid) else { continue }
            var cpu = 0.0
            if let previous = lastProcess[jvm.id], snapshot.cpuNanos >= previous.cpuNanos {
                let wall = now.timeIntervalSince(previous.date)
                if wall > 0 {
                    cpu = Double(snapshot.cpuNanos - previous.cpuNanos) / 1_000_000_000 / wall * 100
                }
            }
            lastProcess[jvm.id] = (snapshot.cpuNanos, now)
            processHistory[jvm.id, default: []].append(
                ProcessSample(date: now, cpuPercent: cpu, residentMB: Double(snapshot.residentBytes) / 1_048_576)
            )
            if processHistory[jvm.id]!.count > maxSamples { processHistory[jvm.id]!.removeFirst() }
        }
    }

    // MARK: - Alerts

    private func evaluateAlerts(for found: [JVMInfo]) {
        for jvm in found {
            var pressure = false
            var gcStorm = false
            let samples = history[jvm.id] ?? []
            if samples.count >= alertWindow {
                let window = samples.suffix(alertWindow)
                if let maxHeap = details[jvm.id]?.maxHeapMB, maxHeap > 0 {
                    pressure = window.allSatisfy { $0.usedMB / maxHeap > 0.9 }
                }
                if let first = window.first, let last = window.last {
                    gcStorm = last.fullGCs - first.fullGCs >= 3
                }
            }
            setAlert(.heapPressure, active: pressure, jvm: jvm,
                     body: "Heap usage has stayed above 90 % of the maximum for about 30 seconds.")
            setAlert(.fullGCStorm, active: gcStorm, jvm: jvm,
                     body: "Three or more full GCs within about 30 seconds.")
        }
    }

    /// Sets or clears an alert; posts a notification only when it turns on.
    private func setAlert(_ kind: AlertKind, active: Bool, jvm: JVMInfo, body: String) {
        var kinds = activeAlerts[jvm.id, default: []]
        if active {
            guard !kinds.contains(kind) else { return }
            kinds.insert(kind)
            activeAlerts[jvm.id] = kinds
            guard alertsEnabled else { return }
            let place = jvm.containerName.map { " in \($0)" } ?? ""
            let title = "JDK Monitor – \(jvm.displayName)\(place)"
            let id = "\(jvm.id)-\(kind.rawValue)"
            Task { await Alerts.post(title: title, body: body, id: id) }
        } else if kinds.contains(kind) {
            kinds.remove(kind)
            activeAlerts[jvm.id] = kinds
        }
    }

    /// A thread dump needs a short safepoint, so deadlocks are checked only every ~30 s.
    private func scheduleDeadlockCheck(for found: [JVMInfo], tools: JDKTools) {
        tick += 1
        guard deadlockCheckEnabled, tick % 15 == 1, !deadlockCheckRunning, !found.isEmpty else { return }
        deadlockCheckRunning = true
        Task {
            var results: [String: Bool] = [:]
            await withTaskGroup(of: (String, Bool?).self) { group in
                for jvm in found {
                    group.addTask {
                        guard let text = try? await tools.jcmd(jvm, ["Thread.print"]) else {
                            return (jvm.id, nil)
                        }
                        return (jvm.id, containsDeadlock(text))
                    }
                }
                for await (id, result) in group {
                    if let result { results[id] = result }
                }
            }
            for jvm in found {
                guard let hasDeadlock = results[jvm.id] else { continue }
                setAlert(.deadlock, active: hasDeadlock, jvm: jvm, body: "A Java-level deadlock was detected.")
            }
            deadlockCheckRunning = false
        }
    }

    // MARK: - Actions

    func threadDump(_ jvm: JVMInfo) async -> ActionOutput? {
        guard let text = await perform({ (tools: JDKTools) -> String in
            try await tools.jcmd(jvm, ["Thread.print"])
        }) else { return nil }
        setAlert(.deadlock, active: containsDeadlock(text), jvm: jvm, body: "A Java-level deadlock was detected.")
        return ActionOutput(text: text)
    }

    /// Local: written by the target JVM itself. Docker: written to /tmp in the container,
    /// copied to the dump folder, then removed. jcmd fails if the file already exists.
    func heapDump(_ jvm: JVMInfo) async -> ActionOutput? {
        let file = DumpFolder.file("heap-\(jvm.filePrefix)", ext: "hprof")
        switch jvm.location {
        case .local:
            return await perform { (tools: JDKTools) -> ActionOutput in
                try Self.ensureNoSpaces(file)
                let output = try await tools.jcmd(jvm, ["GC.heap_dump", file.path], longRunning: true)
                return ActionOutput(text: output + "\nSaved to \(file.path)", openPath: file.path)
            }
        case .docker(let containerID, _):
            let remote = "/tmp/\(file.lastPathComponent)"
            return await perform { (tools: JDKTools) -> ActionOutput in
                let output = try await tools.jcmd(jvm, ["GC.heap_dump", remote], longRunning: true)
                try await tools.dockerCopy(containerID: containerID, from: remote, to: file)
                await tools.dockerRemove(containerID: containerID, path: remote)
                return ActionOutput(text: output + "\nCopied from the container to \(file.path)", openPath: file.path)
            }
        }
    }

    func startFlightRecording(_ jvm: JVMInfo, seconds: Int = 60) async -> ActionOutput? {
        let file = DumpFolder.file("jfr-\(jvm.filePrefix)", ext: "jfr")
        switch jvm.location {
        case .local:
            return await perform { (tools: JDKTools) -> ActionOutput in
                try Self.ensureNoSpaces(file)
                let output = try await tools.jcmd(jvm, ["JFR.start", "duration=\(seconds)s", "filename=\(file.path)"])
                return ActionOutput(
                    text: output + "\nWill be written to \(file.path) after \(seconds)s",
                    openPath: file.path
                )
            }
        case .docker(let containerID, _):
            let remote = "/tmp/\(file.lastPathComponent)"
            let output = await perform { (tools: JDKTools) -> String in
                try await tools.jcmd(jvm, ["JFR.start", "duration=\(seconds)s", "filename=\(remote)"])
            }
            guard let output else { return nil }
            copyRecordingLater(containerID: containerID, remote: remote, to: file, after: seconds + 5)
            return ActionOutput(
                text: output + "\nThe recording is copied to \(file.path) in about \(seconds + 5) s.",
                openPath: file.path
            )
        }
    }

    /// The JFR file is only complete when the recording ends, so copy it after the duration.
    private func copyRecordingLater(containerID: String, remote: String, to file: URL, after seconds: Int) {
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            guard let tools = try? await resolveTools() else { return }
            do {
                try await tools.dockerCopy(containerID: containerID, from: remote, to: file)
                await tools.dockerRemove(containerID: containerID, path: remote)
                if alertsEnabled {
                    await Alerts.post(title: "JFR recording ready", body: file.lastPathComponent, id: "jfr-\(file.lastPathComponent)")
                }
            } catch {
                actionError = "Could not copy the JFR recording from the container: \(error.localizedDescription)"
            }
        }
    }

    /// Note: without -all, HotSpot runs a full GC first so only live objects are counted.
    func classHistogram(_ jvm: JVMInfo) async -> ActionOutput? {
        guard let text = await perform({ (tools: JDKTools) -> String in
            try await tools.jcmd(jvm, ["GC.class_histogram"], longRunning: true)
        }) else { return nil }
        return ActionOutput(text: text)
    }

    func flagsAndCommandLine(_ jvm: JVMInfo) async -> ActionOutput? {
        let text = await perform { (tools: JDKTools) -> String in
            let commandLine = try await tools.jcmd(jvm, ["VM.command_line"])
            let flags = try await tools.jcmd(jvm, ["VM.flags"])
                .replacingOccurrences(of: " -XX:", with: "\n-XX:")
            return commandLine + "\n--- VM flags ---\n" + flags
        }
        return text.map { ActionOutput(text: $0) }
    }

    /// Switches -XX:+HeapDumpOnOutOfMemoryError in the running JVM (manageable flag).
    /// In containers the dump goes to /tmp inside the container.
    func setHeapDumpOnOOM(_ jvm: JVMInfo, enabled: Bool) async {
        let folder = DumpFolder.url
        let isDocker = jvm.isDocker
        let result = await perform { (tools: JDKTools) -> Bool in
            if enabled {
                if !isDocker { try Self.ensureNoSpaces(folder) }
                let path = isDocker ? "/tmp" : folder.path
                _ = try await tools.jcmd(jvm, ["VM.set_flag", "HeapDumpPath", path])
            }
            _ = try await tools.jcmd(jvm, ["VM.set_flag", "HeapDumpOnOutOfMemoryError", enabled ? "true" : "false"])
            return enabled
        }
        if let result, var detail = details[jvm.id] {
            detail.oomDump = result
            details[jvm.id] = detail
        }
    }

    /// Starts unified GC logging in the running JVM (JDK 9+). Only logs from now on.
    /// Docker: the log is written inside the container and copied out when stopped.
    func startGCLog(_ jvm: JVMInfo) async {
        let file = DumpFolder.file("gc-\(jvm.filePrefix)", ext: "log")
        switch jvm.location {
        case .local:
            let result = await perform { (tools: JDKTools) -> String in
                try Self.ensureNoSpaces(file)
                return try await tools.jcmd(jvm, [
                    "VM.log",
                    "output=\(file.path)",
                    "what=gc*=info",
                    "decorators=uptime,time,level,tags",
                    "output_options=filecount=5,filesize=10M"
                ])
            }
            if result != nil {
                gcLogs[jvm.id] = GCLogInfo(fileName: file.lastPathComponent, hostURL: file, containerPath: nil)
            }
        case .docker:
            let remote = "/tmp/\(file.lastPathComponent)"
            let result = await perform { (tools: JDKTools) -> String in
                try await tools.jcmd(jvm, [
                    "VM.log",
                    "output=\(remote)",
                    "what=gc*=info",
                    "decorators=uptime,time,level,tags"
                ])
            }
            if result != nil {
                gcLogs[jvm.id] = GCLogInfo(fileName: file.lastPathComponent, hostURL: nil, containerPath: remote)
            }
        }
    }

    /// Switches off only the output we added (not the JVM's own logging).
    func stopGCLog(_ jvm: JVMInfo) async {
        guard let log = gcLogs[jvm.id] else { return }

        if let remote = log.containerPath, let containerID = jvm.containerID {
            let local = DumpFolder.file("gc-\(jvm.filePrefix)", ext: "log")
            let done = await perform { (tools: JDKTools) -> Bool in
                _ = try await tools.jcmd(jvm, ["VM.log", "output=\(remote)", "what=all=off"])
                try await tools.dockerCopy(containerID: containerID, from: remote, to: local)
                await tools.dockerRemove(containerID: containerID, path: remote)
                return true
            }
            if done != nil {
                gcLogs[jvm.id] = nil
                NSWorkspace.shared.activateFileViewerSelecting([local])
            }
        } else if let url = log.hostURL {
            let result = await perform { (tools: JDKTools) -> String in
                try await tools.jcmd(jvm, ["VM.log", "output=\(url.path)", "what=all=off"])
            }
            if result != nil { gcLogs[jvm.id] = nil }
        }
    }

    func dismissActionError() { actionError = nil }

    /// jcmd joins its arguments with spaces, so paths with spaces would be split.
    private nonisolated static func ensureNoSpaces(_ url: URL) throws {
        if url.path.contains(" ") {
            throw JVMBarError.failed("The dump folder path must not contain spaces: \(url.path)")
        }
    }

    private func perform<T>(_ work: (JDKTools) async throws -> T) async -> T? {
        do {
            let tools = try await resolveTools()
            return try await work(tools)
        } catch {
            self.actionError = error.localizedDescription
            return nil
        }
    }
}

/// Target folder for heap dumps, JFR recordings and saved thread dumps.
/// Configured in Settings ("dumpFolder"); falls back to ~/Downloads.
enum DumpFolder {
    static var url: URL {
        if let path = UserDefaults.standard.string(forKey: "dumpFolder"), !path.isEmpty {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
                return URL(filePath: path)
            }
        }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    }

    static func file(_ prefix: String, ext: String) -> URL {
        let stamp = Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)
            .timeSeparator(.omitted).dateSeparator(.omitted))
        return url.appending(path: "\(prefix)-\(stamp).\(ext)")
    }
}
