import SwiftUI

struct SettingsView: View {
    @Environment(UsageStore.self) private var store
    @AppStorage(GrokConfig.endpointKey) private var grokEndpoint = ""
    @AppStorage(UsageNotifier.enabledKey) private var alertsEnabled = true
    @State private var alertsBlocked = false
    @State private var claudeSessionKey = ""

    var body: some View {
        Form {
            Section("Alerts") {
                Toggle("Notify me at 80% and 90% of a limit", isOn: $alertsEnabled)
                if alertsEnabled && alertsBlocked {
                    Text("macOS is blocking these. Allow AI Usage Bar in System Settings → Notifications.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .task(id: alertsEnabled) {
                guard alertsEnabled else { return }
                alertsBlocked = !(await store.notifier.requestPermission())
            }

            Section("Icons") {
                Text("Add claude, codex, antigravity and grok as .pdf or .png files to use your own icons in the menu bar and cards.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Open icons folder") {
                        _ = ProviderIcons.image(for: .claude) // creates the folder
                        NSWorkspace.shared.open(ProviderIcons.folder)
                    }
                    Button("Reload icons") {
                        ProviderIcons.reload()
                        Task { await store.refresh() }
                    }
                }
            }

            Section("Claude") {
                Text("Signing in to claude.ai keeps the Claude card working even when Claude Code hasn't been used for a while.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Sign in to Claude…") { WebLoginWindow.claude.show() }
                    Button("Sign out") {
                        Task {
                            await WebSession.claude.signOut()
                            await store.refresh()
                        }
                    }
                }
                SecureField("Session key", text: $claudeSessionKey, prompt: Text("sk-ant-sid01-…"))
                HStack {
                    Text("Signed in with Google? Paste the sessionKey cookie from claude.ai in your browser.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Use session key") {
                        let key = claudeSessionKey.trimmingCharacters(in: .whitespacesAndNewlines)
                        claudeSessionKey = ""
                        Task {
                            await WebSession.claude.importCookie(name: "sessionKey", value: key)
                            await store.refresh()
                        }
                    }
                    .disabled(claudeSessionKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            Section("Grok") {
                TextField("Usage endpoint", text: $grokEndpoint, prompt: Text("Default: usage-status endpoint"))
                Text("Leave empty to use the built-in endpoint. Only change this if Grok moves it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Sign in to Grok…") { WebLoginWindow.grok.show() }
                    Button("Sign out") {
                        Task {
                            await WebSession.grok.signOut()
                            await store.refresh()
                        }
                    }
                    Spacer()
                    Button("Refresh now") { Task { await store.refresh() } }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
    }
}
