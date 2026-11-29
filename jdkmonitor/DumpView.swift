import SwiftUI
import UniformTypeIdentifiers

struct DumpDocument: Codable, Hashable {
    var title: String
    var text: String
    /// Base file name (without extension). nil = no "Save to Folder" button.
    var fileName: String? = nil
    /// Enables deadlock banner, thread state counts and per-thread filtering.
    var isThreadDump = false
    /// Produced file (heap dump, JFR) -> enables "Open With".
    var openPath: String? = nil
}

struct DumpView: View {
    let document: DumpDocument
    @State private var query = ""
    @State private var savedURL: URL?
    @State private var errorText: String?

    private var hasDeadlock: Bool {
        document.isThreadDump && containsDeadlock(document.text)
    }

    private struct StateCount: Identifiable {
        let state: String
        let count: Int
        var id: String { state }
    }

    /// e.g. WAITING 31, RUNNABLE 12, BLOCKED 2 (most frequent first)
    private var stateCounts: [StateCount] {
        guard document.isThreadDump else { return [] }
        var counts: [String: Int] = [:]
        for line in document.text.split(separator: "\n") {
            guard let range = line.range(of: "java.lang.Thread.State: ") else { continue }
            let state = line[range.upperBound...].prefix { $0.isLetter || $0 == "_" }
            counts[String(state), default: 0] += 1
        }
        return counts.sorted { $0.value > $1.value }.map { StateCount(state: $0.key, count: $0.value) }
    }

    /// Thread dumps are filtered per thread (blank-line separated blocks), other output per line.
    private var displayedText: String {
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return document.text }
        let separator = document.isThreadDump ? "\n\n" : "\n"
        return document.text
            .components(separatedBy: separator)
            .filter { $0.localizedCaseInsensitiveContains(needle) }
            .joined(separator: separator)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if hasDeadlock {
                Label("Deadlock detected – search the dump for “deadlock”.", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.bold())
                    .foregroundStyle(.white)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.red)
            }
            if !stateCounts.isEmpty {
                HStack(spacing: 14) {
                    ForEach(stateCounts) { entry in
                        Text("\(entry.state) \(entry.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(entry.state == "BLOCKED" ? Color.orange : Color.primary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                Divider()
            }
            ScrollView([.vertical, .horizontal]) {
                Text(displayedText)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .searchable(text: $query, prompt: document.isThreadDump ? "Filter threads" : "Filter lines")
        .navigationTitle(document.title)
        .frame(minWidth: 680, minHeight: 440)
        .toolbar {
            if let path = document.openPath {
                ToolbarItem {
                    openWithMenu(URL(filePath: path))
                }
            }
            if document.fileName != nil {
                ToolbarItem {
                    if let savedURL {
                        Button("Reveal in Finder", systemImage: "folder") {
                            NSWorkspace.shared.activateFileViewerSelecting([savedURL])
                        }
                    } else {
                        Button("Save to Folder", systemImage: "square.and.arrow.down") { save() }
                    }
                }
            }
        }
        .alert("Notice", isPresented: Binding(
            get: { errorText != nil },
            set: { if !$0 { errorText = nil } }
        )) {
            Button("OK") { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
    }

    // MARK: - Open With

    @ViewBuilder
    private func openWithMenu(_ url: URL) -> some View {
        Menu("Open With", systemImage: "arrow.up.forward.app") {
            Button("Default App") { open(url, with: nil) }
            Divider()
            ForEach(applications(toOpen: url), id: \.self) { app in
                Button(FileManager.default.displayName(atPath: app.path)) { open(url, with: app) }
            }
        }
    }

    private func applications(toOpen url: URL) -> [URL] {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return [] }
        return NSWorkspace.shared.urlsForApplications(toOpen: type)
    }

    private func open(_ url: URL, with app: URL?) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            errorText = "The file does not exist (yet). A JFR recording is written when it ends."
            return
        }
        if let app {
            NSWorkspace.shared.open([url], withApplicationAt: app,
                                    configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Save

    private func save() {
        guard let name = document.fileName else { return }
        let url = DumpFolder.file(name, ext: "txt")
        do {
            try document.text.write(to: url, atomically: true, encoding: .utf8)
            savedURL = url
        } catch {
            errorText = "Could not save: \(error.localizedDescription)"
        }
    }
}
