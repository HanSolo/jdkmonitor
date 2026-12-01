import SwiftUI
import Charts

struct JVMListView: View {
    @Environment(JVMMonitor.self) private var monitor

    private static let estimatedRowHeight : CGFloat = 180
    private static let maxListHeight      : CGFloat = 450

    
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let error = monitor.error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if let actionError = monitor.actionError {
                HStack(alignment: .top) {
                    Text(actionError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                    Spacer()
                    Button("Dismiss") { monitor.dismissActionError() }
                        .font(.caption)
                }
            }
            if !monitor.hasLoaded {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Looking for JVMs…")
                }
                .frame(maxWidth: .infinity, minHeight: 80)
            } else if monitor.jvms.isEmpty && monitor.error == nil {
                VStack(spacing: 6) {
                    Image(systemName: "cup.and.saucer")
                        .font(.largeTitle)
                        .foregroundStyle(.primary.opacity(0.8))
                    Text("No running JVMs found")
                        .font(.headline)
                    if let jdk = monitor.jdkPath {
                        Text("Using \(jdk)")
                            .font(.caption2)
                            .foregroundStyle(.primary.opacity(0.8))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if let note = monitor.dockerNote {
                        Text("Docker: \(note)")
                            .font(.caption2)
                            .foregroundStyle(.primary.opacity(0.8))
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 100)
            } else {
                List {
                    ForEach(monitor.jvms) { jvm in
                        JVMRow(jvm: jvm)
                            .padding(.vertical, 6)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                // A List has no intrinsic height, so give it one: grow with the
                // number of JVMs, then scroll once the cap is reached.
                .frame(height: min(CGFloat(monitor.jvms.count) * Self.estimatedRowHeight,
                                   Self.maxListHeight))
            }
            SettingsLink { Text("Settings…") }
                .buttonStyle(.plain)
                .foregroundStyle(.primary.opacity(0.8))
                .simultaneousGesture(TapGesture().onEnded { NSApp.activate() })
            Button("Quit") { NSApplication.shared.terminate(nil) }
                .buttonStyle(.plain)
                .foregroundStyle(.primary.opacity(0.8))
        }
        .padding()
        .frame(width: 400)
    }
}

struct JVMRow: View {
    let jvm: JVMInfo
    @Environment(JVMMonitor.self) private var monitor
    @Environment(\.openWindow) private var openWindow

    private var heap: [HeapSample] { monitor.history[jvm.id] ?? [] }
    private var process: [ProcessSample] { monitor.processHistory[jvm.id] ?? [] }
    private var detail: JVMDetails? { monitor.details[jvm.id] }
    private var alerts: [AlertKind] {
        (monitor.activeAlerts[jvm.id] ?? []).sorted { $0.rawValue < $1.rawValue }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            if let detail {
                Text("\(detail.vendor) \(detail.javaVersion) · up \(detail.uptimeText())")
                    .font(.caption)
                    .foregroundStyle(.primary.opacity(0.8))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            charts
            actions
            gcLogRow
        }
    }

    // MARK: - Parts

    private var header: some View {
        HStack(spacing: 8) {
            if jvm.isDocker {
                Image(systemName: "shippingbox")
                    .help("Runs in a Docker container")
            }
            Text(jvm.displayName).font(.headline).lineLimit(1)
            if let name = jvm.containerName {
                Text(name)
                    .font(.caption)
                    .foregroundStyle(.primary.opacity(0.8))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            ForEach(alerts, id: \.self) { kind in
                Label(kind.label, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2.bold())
                    .foregroundStyle(kind == .deadlock ? Color.red : Color.orange)
            }
            Spacer()
            Text("PID \(jvm.pid)").font(.caption).foregroundStyle(.primary.opacity(0.8))
        }
    }

    private var charts: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                if let last = heap.last {
                    let limit = detail?.maxHeapMB ?? last.capacityMB
                    Text("Heap \(last.usedMB, format: .number.precision(.fractionLength(0))) / \(limit, format: .number.precision(.fractionLength(0))) MB")
                        .font(.caption)
                        .foregroundStyle(.primary.opacity(0.8))
                }
                Chart(heap) { sample in
                    AreaMark(x: .value("Time", sample.date), y: .value("Used MB", sample.usedMB))
                        .foregroundStyle(.tint.opacity(0.25))
                    LineMark(x: .value("Time", sample.date), y: .value("Used MB", sample.usedMB))
                }
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .frame(height: 36)
            }
            VStack(alignment: .leading, spacing: 2) {
                if let last = process.last {
                    let memoryLabel = jvm.isDocker ? "Container" : "RSS"
                    Text("CPU \(last.cpuPercent, format: .number.precision(.fractionLength(0))) % · \(memoryLabel) \(last.residentMB, format: .number.precision(.fractionLength(0))) MB")
                        .font(.caption)
                        .foregroundStyle(.primary.opacity(0.8))
                }
                Chart(process) { sample in
                    LineMark(x: .value("Time", sample.date), y: .value("CPU %", sample.cpuPercent))
                        .foregroundStyle(.orange)
                }
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .chartYScale(domain: 0...max(100, process.map(\.cpuPercent).max() ?? 100))
                .frame(height: 36)
            }
        }
    }

    private var actions: some View {
        HStack {
            Button("Thread dump") {
                show("Thread dump – \(title)", fileName: "threads-\(jvm.filePrefix)", isThreadDump: true) {
                    await monitor.threadDump(jvm)
                }
            }
            Button("Heap dump") {
                show("Heap dump – \(title)") { await monitor.heapDump(jvm) }
            }
            Button("JFR 60 s") {
                show("JFR – \(title)") { await monitor.startFlightRecording(jvm) }
            }
            Spacer()
            Menu("More") {
                Button("Class histogram (runs a GC)") {
                    show("Class histogram – \(title)", fileName: "histogram-\(jvm.filePrefix)") {
                        await monitor.classHistogram(jvm)
                    }
                }
                Button("Flags & command line") {
                    show("Flags – \(title)") { await monitor.flagsAndCommandLine(jvm) }
                }
                if let detail {
                    Divider()
                    Toggle(jvm.isDocker ? "Heap dump on OutOfMemoryError (in container)" : "Heap dump on OutOfMemoryError",
                           isOn: Binding(
                               get: { detail.oomDump },
                               set: { enabled in Task { await monitor.setHeapDumpOnOOM(jvm, enabled: enabled) } }
                           ))
                }
            }
            .menuIndicator(.visible)
            .fixedSize()
        }
        .font(.caption)
    }

    private var gcLogRow: some View {
        HStack {
            if let log = monitor.gcLogs[jvm.id] {
                Button(jvm.isDocker ? "Stop GC log & copy" : "Stop GC log") {
                    Task { await monitor.stopGCLog(jvm) }
                }
                Text(log.fileName)
                    .foregroundStyle(.primary.opacity(0.8))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let url = log.hostURL {
                    Button("Reveal in Finder", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                    .labelStyle(.iconOnly)
                }
            } else {
                Button("Start GC log") { Task { await monitor.startGCLog(jvm) } }
            }
        }
        .font(.caption)
    }

    // MARK: - Helpers

    private var title: String {
        jvm.containerName.map { "\(jvm.displayName) (\($0))" } ?? jvm.displayName
    }

    private func show(
        _ title: String,
        fileName: String? = nil,
        isThreadDump: Bool = false,
        _ action: @escaping () async -> ActionOutput?
    ) {
        Task {
            if let output = await action() {
                openWindow(value: DumpDocument(
                    title: title,
                    text: output.text,
                    fileName: fileName,
                    isThreadDump: isThreadDump,
                    openPath: output.openPath
                ))
            }
        }
    }
}
