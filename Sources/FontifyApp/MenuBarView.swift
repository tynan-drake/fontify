import SwiftUI
import FontifyCore

struct MenuBarView: View {
    @Bindable var appState: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack {
                Image(systemName: "viewfinder.circle.fill")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Fontify")
                        .font(.headline)
                    Text("macOS & Mobile UI Inspector")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("100% Local")
                    .font(.system(size: 9.5, weight: .semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.green.opacity(0.16), in: Capsule())
                    .foregroundStyle(.green)
            }

            // Primary Live Inspect Toggle
            Button {
                appState.toggleLiveInspection()
            } label: {
                HStack {
                    Image(systemName: appState.isLiveInspecting ? "stop.circle.fill" : "cursorarrow.rays")
                    Text(appState.isLiveInspecting ? "Stop Live Inspect" : "Inspect Live Apps")
                        .fontWeight(.semibold)
                    Spacer()
                    Text(GlobalHotKeyManager.defaultShortcutLabel)
                        .font(.system(size: 11, design: .monospaced))
                        .opacity(0.75)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint(appState.isLiveInspecting ? .red : .accentColor)

            // Screenshot & Mobile Actions
            VStack(spacing: 6) {
                actionButton(title: "Capture Region / Window", icon: "crop", shortcut: nil) {
                    appState.captureInteractiveRegion()
                }
                actionButton(title: "Freeze Current Screen", icon: "snowflake", shortcut: "F") {
                    appState.freezeCurrentScreen()
                }
                actionButton(title: "Open Desktop / Mobile Image…", icon: "photo", shortcut: nil) {
                    appState.openScreenshotFilePicker()
                }
                actionButton(title: "Paste Screenshot from Clipboard", icon: "doc.on.clipboard", shortcut: "⌘V") {
                    appState.pasteScreenshotFromClipboard()
                }
                actionButton(title: "Copy AX Font Diagnostics", icon: "stethoscope", shortcut: nil) {
                    appState.copyTextMarkerDiagnostics()
                }
            }

            Divider()

            // Permissions Status
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Permissions")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Refresh") { appState.refreshPermissions() }
                        .buttonStyle(.link)
                        .font(.caption2)
                }

                permissionRow(
                    title: "Accessibility (Live Hover)",
                    granted: appState.permissions.accessibilityGranted,
                    onGrant: {
                        PermissionsManager.requestAccessibilityPrompt()
                        PermissionsManager.openAccessibilitySettings()
                    }
                )
                permissionRow(
                    title: "Screen Recording (Colors & Fonts)",
                    granted: appState.permissions.screenRecordingGranted,
                    onGrant: {
                        PermissionsManager.requestScreenRecordingPrompt()
                        PermissionsManager.openScreenRecordingSettings()
                    }
                )
            }

            Divider()

            // Quick Preferences
            HStack {
                Text("Units")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("Units", selection: $appState.preferredUnit) {
                    ForEach(MeasurementUnit.allCases) { u in
                        Text(u.label).tag(u)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 96)
            }

            HStack {
                Text("Colors")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("Colors", selection: $appState.colorFormat) {
                    ForEach(ColorFormat.allCases) { fmt in
                        Text(fmt.rawValue).tag(fmt)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 144)
            }

            Toggle("Strict App Fonts", isOn: $appState.strictAppFonts)
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.caption)
                .help("When fonts look nearly identical, strongly prefer the ones the inspected app ships or names in its CSS")

            Toggle("Exact Fonts in Electron Apps", isOn: $appState.useElectronInspector)
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.caption)
                .help("Reads the real font from apps like VS Code and GitHub Desktop by briefly opening a debugging port (localhost:9229) in the app you inspect. Other programs on this Mac could connect while it is open. It closes after 5 idle seconds.")

            if let msg = appState.statusMessage {
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }

            Divider()

            HStack {
                Button("Inspector Window") {
                    appState.openScreenshotInspectorWindow()
                }
                .controlSize(.small)
                Spacer()
                Button("Quit") {
                    NSApp.terminate(nil)
                }
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 300)
        .onAppear {
            appState.refreshPermissions()
        }
    }

    private func actionButton(title: String, icon: String, shortcut: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .frame(width: 16)
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.system(size: 12.5))
                Spacer()
                if let shortcut {
                    Text(shortcut)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.7), in: RoundedRectangle(cornerRadius: 6))
    }

    private func permissionRow(title: String, granted: Bool, onGrant: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(granted ? .green : .orange)
                .font(.caption)
            Text(title)
                .font(.caption)
                .lineLimit(1)
            Spacer()
            if !granted {
                Button("Grant") { onGrant() }
                    .controlSize(.mini)
            }
        }
    }
}
