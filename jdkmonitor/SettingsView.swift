import SwiftUI
import ServiceManagement
import UniformTypeIdentifiers

struct SettingsView: View {
    @AppStorage("dumpFolder") private var dumpFolder = ""
    @AppStorage("alertsEnabled") private var alertsEnabled = true
    @AppStorage("deadlockCheck") private var deadlockCheck = true
    @AppStorage("dockerEnabled") private var dockerEnabled = true
    /// nil while looking, and when Docker is not installed (the Docker section stays hidden).
    @State private var dockerPath: URL?
    @State private var picking = false
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    var body: some View {
        Form {
            Section("Files") {
                LabeledContent("Dump folder") {
                    HStack {
                        Text(dumpFolder.isEmpty ? "Downloads (default)" : dumpFolder)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button("Choose…") { picking = true }
                        if !dumpFolder.isEmpty {
                            Button("Reset") { dumpFolder = "" }
                        }
                    }
                }
                Text("Used for heap dumps, JFR recordings, GC logs and saved thread dumps. The path must not contain spaces.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Monitoring") {
                Toggle("Notify on problems", isOn: $alertsEnabled)
                Text("Heap above 90 % of the maximum for ~30 s, three or more full GCs within ~30 s, or a deadlock.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Check for deadlocks every 30 s", isOn: $deadlockCheck)
                Text("Takes a thread dump of each JVM, which pauses it briefly.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let dockerPath {
                Section("Docker") {
                    Toggle("Include JVMs in Docker containers", isOn: $dockerEnabled)
                    Text("Found at \(dockerPath.path). Uses docker exec, so the container needs a full JDK (jcmd) and must be running.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("General") {
                Toggle("Launch at login", isOn: $launchAtLogin)
                if let loginError {
                    Text(loginError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { dumpFolder = url.path }
        }
        .task { dockerPath = await DockerLocator.find() }
        .onChange(of: alertsEnabled) { _, enabled in
            if enabled { Task { await Alerts.requestAuthorization() } }
        }
        .onChange(of: launchAtLogin) { _, enabled in
            let isRegistered = SMAppService.mainApp.status == .enabled
            guard enabled != isRegistered else { return }
            do {
                if enabled {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
                loginError = nil
            } catch {
                loginError = error.localizedDescription
                launchAtLogin = SMAppService.mainApp.status == .enabled
            }
        }
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }
}
