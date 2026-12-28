import SwiftUI

struct SettingsView: View {
    @Environment(UsageStore.self) private var store
    @AppStorage(GrokConfig.endpointKey) private var grokEndpoint = ""
    @AppStorage(UsageNotifier.enabledKey) private var alertsEnabled = true
    @State private var alertsBlocked = false

    var body: some View {
        Form {
            Section("Alerts") {
                Toggle("Notify me at 80% and 90% of a limit, and when a sign-in expires", isOn: $alertsEnabled)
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
                AccountRow(session: .claude, login: .claude)
                Text("Signing in to claude.ai keeps the Claude card working even when Claude Code hasn't been used for a while.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                DisclosureGroup("Use a session key instead") {
                    SessionKeyForm()
                }
            }

            Section("Grok") {
                AccountRow(session: .grok, login: .grok)
                TextField("Usage endpoint", text: $grokEndpoint, prompt: Text("Default: usage-status endpoint"))
                Text("Leave empty to use the built-in endpoint. Only change this if Grok moves it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Refresh now") { Task { await store.refresh([.grok]) } }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
    }
}

/// Whether you're signed in to a website, with the one button that makes sense next.
private struct AccountRow: View {
    @Environment(UsageStore.self) private var store
    let session: WebSession
    let login: WebLoginWindow

    var body: some View {
        HStack {
            switch session.connection {
            case .signedIn:
                Label("Signed in to \(session.domain)", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .expired:
                Label("Sign-in expired", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            case .signedOut:
                Label("Not signed in", systemImage: "person.crop.circle")
                    .foregroundStyle(.secondary)
            case .unknown:
                Label("Not checked yet", systemImage: "person.crop.circle")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if session.connection != .signedIn {
                Button(session.connection == .expired ? "Sign in again…" : "Sign in…") { login.show() }
            }
            if session.connection != .signedOut {
                Button("Sign out") {
                    Task {
                        await session.signOut()
                        await store.refresh([login.provider])
                    }
                }
            }
        }
    }
}

private struct SessionKeyForm: View {
    @Environment(UsageStore.self) private var store
    @State private var key = ""
    @State private var isChecking = false
    @State private var problem: String?

    var body: some View {
        Text("If you can't sign in with email, copy the sessionKey cookie for claude.ai from your browser. Treat it like a password.")
            .font(.caption)
            .foregroundStyle(.secondary)
        SecureField("Session key", text: $key, prompt: Text("sk-ant-sid…"))
        HStack {
            if let problem {
                Text(problem)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            Spacer()
            if isChecking { ProgressView().controlSize(.small) }
            Button("Use session key") {
                isChecking = true
                problem = nil
                Task {
                    do {
                        try await ClaudeAdapter.signIn(withSessionKey: key)
                        key = ""
                    } catch {
                        problem = error.localizedDescription
                    }
                    isChecking = false
                    await store.refresh([.claude])
                }
            }
            .disabled(isChecking || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
}
