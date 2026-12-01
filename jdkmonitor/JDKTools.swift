import Foundation

nonisolated struct CommandResult: Sendable {
    let stdout: String
    let stderr: String
    let status: Int32
}

nonisolated enum JVMBarError: LocalizedError {
    case noJDK
    case parse(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .noJDK:           "No JDK found (java_home returned nothing) and Docker is not available."
        case .parse(let s):    "Could not parse output: \(s)"
        case .failed(let s):   s
        }
    }
}

nonisolated private final class TimeoutFlag: @unchecked Sendable {
    var fired = false
}

nonisolated private final class DataBox: @unchecked Sendable {
    var data = Data()
}

nonisolated enum Command {
    /// Runs an executable and returns stdout/stderr. Both pipes are drained
    /// concurrently so large outputs (thread dumps) cannot block the child.
    /// With a timeout the process is terminated and an error is thrown.
    ///
    /// The blocking work runs on Dispatch threads, not on Swift's cooperative pool: that pool
    /// only has about one thread per CPU core, and a dozen waiting `jcmd` processes would
    /// otherwise starve every other task in the app (including the JVM scan).
    static func run(_ executable: URL, _ arguments: [String], timeout: TimeInterval? = nil) async throws -> CommandResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    continuation.resume(returning: try runBlocking(executable, arguments, timeout: timeout))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func runBlocking(_ executable: URL, _ arguments: [String], timeout: TimeInterval?) throws -> CommandResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()

        let flag = TimeoutFlag()
        let running = process
        let watchdog = timeout.map { limit -> DispatchWorkItem in
            let item = DispatchWorkItem {
                if running.isRunning {
                    flag.fired = true
                    running.terminate()
                    // A process that ignores SIGTERM would keep the pipe reads (and the app) blocked.
                    let pid = running.processIdentifier
                    let killer = DispatchWorkItem {
                        if running.isRunning { kill(pid, SIGKILL) }
                    }
                    DispatchQueue.global().asyncAfter(deadline: .now() + 2, execute: killer)
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + limit, execute: item)
            return item
        }

        let errBox = DataBox()
        let errDone = DispatchGroup()
        errDone.enter()
        DispatchQueue.global(qos: .utility).async {
            errBox.data = err.fileHandleForReading.readDataToEndOfFile()
            errDone.leave()
        }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        errDone.wait()
        process.waitUntilExit()
        watchdog?.cancel()

        if flag.fired, let timeout {
            throw JVMBarError.failed("\(executable.lastPathComponent) did not answer within \(Int(timeout)) s.")
        }
        return CommandResult(
            stdout: String(decoding: outData, as: UTF8.self),
            stderr: String(decoding: errBox.data, as: UTF8.self),
            status: process.terminationStatus
        )
    }
}

/// Where a JVM runs.
nonisolated enum JVMLocation: Hashable, Sendable {
    case local
    case docker(containerID: String, name: String)
}

nonisolated struct JVMInfo: Identifiable, Hashable, Sendable {
    let location: JVMLocation
    let pid: Int32
    let mainClass: String

    /// Unique across locations (PIDs inside containers start at 1 again).
    var id: String {
        switch location {
        case .local:                    "local-\(pid)"
        case .docker(let containerID, _): "docker-\(containerID)-\(pid)"
        }
    }

    var isDocker: Bool {
        if case .docker = location { return true }
        return false
    }

    var containerID: String? {
        if case .docker(let containerID, _) = location { return containerID }
        return nil
    }

    var containerName: String? {
        if case .docker(_, let name) = location { return name }
        return nil
    }

    /// Used in file names: "1234" or "my-container-1".
    var filePrefix: String {
        switch location {
        case .local:                 "\(pid)"
        case .docker(_, let name):   "\(name)-\(pid)"
        }
    }

    /// "com.example.app.Main" -> "Main"; "/path/app.jar" -> "app.jar"
    var displayName: String {
        let last = mainClass.split(whereSeparator: { $0 == "." || $0 == "/" }).last
        if mainClass.hasSuffix(".jar") {
            return mainClass.split(separator: "/").last.map(String.init) ?? mainClass
        }
        return last.map(String.init) ?? mainClass
    }
}

nonisolated struct HeapSample: Identifiable, Sendable {
    let date: Date
    let usedMB: Double
    let capacityMB: Double
    /// Cumulative number of full GCs (jstat column FGC).
    let fullGCs: Double
    var id: Date { date }
}

/// Static facts about a running JVM, fetched once per process.
nonisolated struct JVMDetails: Sendable {
    var javaVersion: String
    var vendor: String
    var javaHome: String
    var startDate: Date
    var maxHeapMB: Double?
    var oomDump: Bool

    func uptimeText(now: Date = .now) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute, .second]
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 2
        return formatter.string(from: max(0, now.timeIntervalSince(startDate))) ?? ""
    }
}

/// HotSpot prints "Found one Java-level deadlock:" or "Found 2 deadlocks." in thread dumps.
nonisolated func containsDeadlock(_ threadDump: String) -> Bool {
    threadDump.contains("Found one Java-level deadlock")
        || threadDump.range(of: #"Found \d+ deadlocks?"#, options: .regularExpression) != nil
}

/// Runs the JDK tools (jcmd, jstat) either from a local JDK or inside a Docker container.
nonisolated struct JDKTools: Sendable {
    /// Local JDK home, nil if none was found.
    let home: URL?
    /// Docker CLI, nil if Docker is not installed or disabled.
    let docker: URL?

    /// Uses the system default JDK. Replace with your own JDK finder
    /// and prefer the *newest* installed JDK (newer jcmd can attach to older JVMs).
    static func locateLocalHome() async -> URL? {
        guard let result = try? await Command.run(URL(filePath: "/usr/libexec/java_home"), [], timeout: 10),
              result.status == 0 else { return nil }
        let path = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : URL(filePath: path)
    }

    /// Local: <jdk>/bin/<tool> <args>. Docker: docker exec <container> <tool> <args>.
    /// Inside containers the tool is looked up on the image's PATH.
    /// Without `longRunning` every call is killed after `timeout` seconds, so a JVM that
    /// cannot be attached to (suspended in a debugger, stuck at a safepoint) cannot hang the app.
    func run(_ tool: String, _ args: [String], at location: JVMLocation,
             longRunning: Bool = false, timeout: TimeInterval = 20) async throws -> CommandResult {
        let limit: TimeInterval? = longRunning ? nil : timeout
        switch location {
        case .local:
            guard let home else { throw JVMBarError.noJDK }
            return try await Command.run(home.appending(path: "bin/\(tool)"), args, timeout: limit)
        case .docker(let containerID, _):
            guard let docker else { throw JVMBarError.failed("Docker CLI not found.") }
            return try await Command.run(docker, ["exec", containerID, tool] + args, timeout: limit)
        }
    }

    /// `jcmd -l` prints "<pid> <main class or jar> [args]" per line.
    static func parseJcmdList(_ output: String, location: JVMLocation) -> [JVMInfo] {
        output
            .split(separator: "\n")
            .compactMap { line -> JVMInfo? in
                let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
                guard parts.count >= 2, let pid = Int32(parts[0]) else { return nil }
                let main = String(parts[1])
                if main.contains("JCmd") || main.hasPrefix("--") { return nil } // ourselves / unavailable
                return JVMInfo(location: location, pid: pid, mainClass: main)
            }
    }

    func listLocalJVMs() async throws -> [JVMInfo] {
        let result = try await run("jcmd", ["-l"], at: .local, timeout: 10)
        return Self.parseJcmdList(result.stdout, location: .local).filter { Self.isAlive($0.pid) }
    }

    /// Some JDKs keep listing a JVM after it exited (stale hsperfdata file), so verify the PID.
    private static func isAlive(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    /// `jstat -gc <pid>` -> header line + value line (values in KB).
    func heapSample(_ jvm: JVMInfo) async throws -> HeapSample {
        let result = try await run("jstat", ["-gc", String(jvm.pid)], at: jvm.location, timeout: 5)
        let lines = result.stdout.split(separator: "\n").map(String.init)
        guard lines.count >= 2 else { throw JVMBarError.parse(result.stdout + result.stderr) }

        let keys = lines[0].split(whereSeparator: \.isWhitespace).map(String.init)
        // jstat honours the system locale: "12,5" on German systems.
        let values = lines[1].split(whereSeparator: \.isWhitespace)
            .map { Double($0.replacing(",", with: ".")) ?? 0 }
        let table = Dictionary(zip(keys, values), uniquingKeysWith: { first, _ in first })

        let used = ["S0U", "S1U", "EU", "OU"].compactMap { table[$0] }.reduce(0, +)
        let capacity = ["S0C", "S1C", "EC", "OC"].compactMap { table[$0] }.reduce(0, +)
        return HeapSample(date: .now, usedMB: used / 1024, capacityMB: capacity / 1024, fullGCs: table["FGC"] ?? 0)
    }

    /// Generic diagnostic command, e.g. ["Thread.print"] or ["GC.heap_dump", path].
    /// `longRunning` disables the timeout (heap dumps, histograms).
    func jcmd(_ jvm: JVMInfo, _ command: [String], longRunning: Bool = false) async throws -> String {
        let result = try await run("jcmd", [String(jvm.pid)] + command, at: jvm.location, longRunning: longRunning)
        guard result.status == 0 else {
            throw JVMBarError.failed(result.stderr.isEmpty ? result.stdout : result.stderr)
        }
        return result.stdout
    }

    /// Version, vendor, uptime, max heap and OOM-dump flag of one JVM.
    func details(_ jvm: JVMInfo) async throws -> JVMDetails {
        // Sequential on purpose: one attach at a time per JVM.
        let propertiesText = try await jcmd(jvm, ["VM.system_properties"])
        let uptimeText = try await jcmd(jvm, ["VM.uptime"])
        let flagsText = try await jcmd(jvm, ["VM.flags", "-all"])

        let properties = Self.parseProperties(propertiesText)
        let uptimeSeconds = uptimeText
            .split(separator: "\n")
            .compactMap { line -> Double? in
                guard let token = line.split(separator: " ").first else { return nil }
                return Double(token.replacing(",", with: "."))
            }
            .last ?? 0

        return JVMDetails(
            javaVersion: properties["java.runtime.version"] ?? properties["java.version"] ?? "?",
            vendor: properties["java.vendor"] ?? "",
            javaHome: properties["java.home"] ?? "",
            startDate: Date.now.addingTimeInterval(-uptimeSeconds),
            maxHeapMB: Self.flagValue("MaxHeapSize", in: flagsText)
                .flatMap { Double($0) }
                .map { $0 / 1_048_576 },
            oomDump: Self.flagValue("HeapDumpOnOutOfMemoryError", in: flagsText) == "true"
        )
    }

    /// Lines of `VM.system_properties` look like "java.vendor=Eclipse Adoptium".
    private static func parseProperties(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(separator: "\n") where !line.hasPrefix("#") {
            guard let separator = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<separator])
            let value = String(line[line.index(after: separator)...])
                .replacingOccurrences(of: "\\:", with: ":")
            result[key] = value
        }
        return result
    }

    /// Extracts the value of a flag from `VM.flags -all` ("bool Name = false {manageable}").
    private static func flagValue(_ name: String, in text: String) -> String? {
        guard let range = text.range(of: "\\b\(name)\\s*=\\s*\\S+", options: .regularExpression) else { return nil }
        return text[range]
            .split(separator: "=")
            .last
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }
}
