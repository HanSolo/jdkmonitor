import Foundation

/// Finds the Docker CLI. Returns nil when Docker is not installed, which
/// switches off every Docker feature in the app.
nonisolated enum DockerLocator {
    static func find() async -> URL? {
        let home = NSHomeDirectory()
        let candidates = [
            "/usr/local/bin/docker",                                   // Docker Desktop, Intel Homebrew
            "/opt/homebrew/bin/docker",                                // Homebrew (Apple Silicon), Colima
            "/Applications/Docker.app/Contents/Resources/bin/docker",
            "\(home)/.orbstack/bin/docker",                            // OrbStack
            "\(home)/.rd/bin/docker",                                  // Rancher Desktop
            "/usr/bin/docker"
        ]
        if let hit = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return URL(filePath: hit)
        }

        // GUI apps start with a minimal PATH, so ask the login shell as a fallback.
        guard let result = try? await Command.run(URL(filePath: "/bin/zsh"), ["-l", "-c", "command -v docker"], timeout: 5),
              result.status == 0,
              let path = result.stdout.split(separator: "\n").last.map({ String($0).trimmingCharacters(in: .whitespaces) }),
              FileManager.default.isExecutableFile(atPath: path)
        else { return nil }
        return URL(filePath: path)
    }
}

nonisolated struct DockerDiscovery: Sendable {
    var jvms: [JVMInfo] = []
    /// All running containers (to forget stale entries).
    var containerIDs: Set<String> = []
    /// Containers without jcmd (JRE-only or distroless images).
    var withoutJDK: Set<String> = []
    /// Set when `docker ps` failed, e.g. the daemon is not running.
    var daemonError: String?
}

nonisolated struct ContainerStat: Sendable {
    let cpuPercent: Double
    let memoryMB: Double
}

nonisolated private enum ContainerProbe: Sendable {
    case jvms([JVMInfo])
    case noJDK
    case failed
}

nonisolated extension JDKTools {
    /// Lists running containers and the JVMs inside them (`docker exec <id> jcmd -l`).
    func discoverDocker(skipping: Set<String>) async -> DockerDiscovery {
        var result = DockerDiscovery()
        guard let docker else { return result }

        let list: CommandResult
        do {
            list = try await Command.run(docker, ["ps", "--format", "{{.ID}}|{{.Names}}"], timeout: 8)
        } catch {
            result.daemonError = error.localizedDescription
            return result
        }
        guard list.status == 0 else {
            let message = list.stderr.split(separator: "\n").first.map(String.init) ?? "docker ps failed"
            result.daemonError = message
            return result
        }

        let containers = list.stdout.split(separator: "\n").compactMap { line -> (id: String, name: String)? in
            let parts = line.split(separator: "|", maxSplits: 1)
            guard parts.count == 2 else { return nil }
            return (String(parts[0]), String(parts[1]))
        }
        result.containerIDs = Set(containers.map(\.id))

        await withTaskGroup(of: (String, ContainerProbe).self) { group in
            for container in containers where !skipping.contains(container.id) {
                group.addTask {
                    let location = JVMLocation.docker(containerID: container.id, name: container.name)
                    guard let output = try? await Command.run(docker, ["exec", container.id, "jcmd", "-l"], timeout: 15) else {
                        return (container.id, .failed)
                    }
                    // 126/127: command cannot be invoked / not found
                    if output.status == 126 || output.status == 127 { return (container.id, .noJDK) }
                    guard output.status == 0 else { return (container.id, .failed) }
                    return (container.id, .jvms(JDKTools.parseJcmdList(output.stdout, location: location)))
                }
            }
            for await (id, probe) in group {
                switch probe {
                case .jvms(let jvms): result.jvms += jvms
                case .noJDK:          result.withoutJDK.insert(id)
                case .failed:         break
                }
            }
        }
        result.jvms.sort { ($0.containerName ?? "", $0.pid) < ($1.containerName ?? "", $1.pid) }
        return result
    }

    /// CPU and memory per container (`docker stats` samples for about a second).
    func dockerStats() async -> [String: ContainerStat] {
        guard let docker,
              let result = try? await Command.run(
                  docker, ["stats", "--no-stream", "--format", "{{.ID}}|{{.CPUPerc}}|{{.MemUsage}}"], timeout: 15),
              result.status == 0
        else { return [:] }

        var stats: [String: ContainerStat] = [:]
        for line in result.stdout.split(separator: "\n") {
            let parts = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3 else { continue }
            let cpu = Double(parts[1].replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces)) ?? 0
            let used = parts[2].components(separatedBy: " / ").first ?? ""
            stats[parts[0]] = ContainerStat(cpuPercent: cpu, memoryMB: Self.megabytes(from: used) ?? 0)
        }
        return stats
    }

    func dockerCopy(containerID: String, from remotePath: String, to local: URL) async throws {
        guard let docker else { throw JVMBarError.failed("Docker CLI not found.") }
        let result = try await Command.run(docker, ["cp", "\(containerID):\(remotePath)", local.path])
        guard result.status == 0 else {
            throw JVMBarError.failed(result.stderr.isEmpty ? "docker cp failed" : result.stderr)
        }
    }

    /// Best-effort cleanup of files we created inside a container.
    func dockerRemove(containerID: String, path: String) async {
        guard let docker else { return }
        _ = try? await Command.run(docker, ["exec", containerID, "rm", "-f", path], timeout: 15)
    }

    /// "512MiB", "1.5GiB", "300kB" -> megabytes (binary).
    private static func megabytes(from text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        // Longer suffixes first: "GiB" also ends with "B".
        let units: [(suffix: String, factor: Double)] = [
            ("GiB", 1024), ("MiB", 1), ("KiB", 1.0 / 1024),
            ("GB", 1_000_000_000 / 1_048_576), ("MB", 1_000_000 / 1_048_576), ("kB", 1000 / 1_048_576),
            ("B", 1 / 1_048_576)
        ]
        for unit in units where trimmed.hasSuffix(unit.suffix) {
            let number = trimmed.dropLast(unit.suffix.count).trimmingCharacters(in: .whitespaces)
            return Double(number).map { $0 * unit.factor }
        }
        return nil
    }
}
