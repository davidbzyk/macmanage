import SwiftUI

/// First-run explainer for Full Disk Access. Three actions:
///  - Open System Settings (deep-link to the Privacy → Full Disk Access pane)
///  - "I've Granted It — Re-check" runs `FDAStatus.check()` again
///  - "Skip for now" sets `AppSettings.fdaSetupCompleted` so the view doesn't re-appear;
///    the app still surfaces a warning when scans encounter FDA-gated paths
struct FirstRunFDAView: View {
    let onDismiss: () -> Void
    @State private var lastStatus: FDAStatus = FDAStatus.check()

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "lock.shield")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)

            VStack(spacing: 6) {
                Text("Grant Full Disk Access")
                    .font(.title2.weight(.semibold))
                Text("MacManage needs Full Disk Access to compute disk usage across ~/Library and other system-protected folders. Without it, scans will silently skip those paths.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: 460)

            if lastStatus == .granted {
                Label("Full Disk Access granted", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }

            HStack(spacing: 12) {
                Button {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                        NSWorkspace.shared.open(url)
                    }
                } label: {
                    Label("Open System Settings", systemImage: "gearshape")
                }
                .buttonStyle(.borderedProminent)

                Button {
                    lastStatus = FDAStatus.check()
                    if lastStatus == .granted {
                        onDismiss()
                    }
                } label: {
                    Label("I've Granted It — Re-check", systemImage: "arrow.clockwise")
                }
            }

            Button {
                onDismiss()
            } label: {
                Text("Skip for now")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityHint("Continues without Full Disk Access; scans will skip protected paths.")
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
