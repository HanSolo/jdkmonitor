import SwiftUI

@main
struct JDKMonitorApp: App {
    @State private var monitor = JVMMonitor()

    var body: some Scene {
        MenuBarExtra("JDK Monitor", systemImage: "cup.and.heat.waves") {
            JVMListView()
                .environment(monitor)
        }
        .menuBarExtraStyle(.window)

        WindowGroup("Output", for: DumpDocument.self) { $document in
            if let document {
                DumpView(document: document)
            }
        }

        Settings { SettingsView() }
    }
}
