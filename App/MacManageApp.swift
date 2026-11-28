import SwiftUI

@main
struct MacManageApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
                .frame(minWidth: 720, minHeight: 480)
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Scan…") {
                    // Disabled: scans start from the sidebar's "Scan Folder…" button.
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(true)
            }
        }

        Settings {
            SettingsPlaceholderView()
        }
    }
}

struct SettingsPlaceholderView: View {
    var body: some View {
        Text("There are no settings to adjust yet.")
            .padding()
            .frame(width: 420, height: 200)
    }
}
