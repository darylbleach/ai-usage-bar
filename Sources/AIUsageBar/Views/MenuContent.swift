import ServiceManagement
import SwiftUI

struct MenuContent: View {
    @Environment(UsageStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Subscription limits")
                    .font(.headline)
                Spacer()
                if store.isRefreshing {
                    ProgressView().controlSize(.small)
                } else if let last = store.lastRefresh {
                    RelativeTimeText(date: last)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            UpdateBanner(updater: store.updater)

            ForEach(ProviderID.allCases) { provider in
                ProviderCard(snapshot: store.snapshots[provider] ?? .loading(provider))
            }

            Divider()
            FooterBar()
        }
        .padding(12)
        .frame(width: 420)
        .onAppear {
            store.updater.check()
            Task { await store.refreshSignedOut() }
        }
    }
}

private struct FooterBar: View {
    @Environment(UsageStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        HStack(spacing: 14) {
            Button {
                Task { await store.refresh() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .keyboardShortcut("r")

            Toggle("Launch at login", isOn: $launchAtLogin)
                .toggleStyle(.checkbox)
                .onChange(of: launchAtLogin) { _, enabled in
                    setLaunchAtLogin(enabled)
                }

            Spacer()

            Button {
                dismiss() // the panel floats above normal windows and would cover Settings
                SettingsWindow.shared.show(store: store)
            } label: {
                Image(systemName: "gearshape")
            }
            .keyboardShortcut(",")
            .help("Settings")
            .accessibilityLabel("Settings")

            Button("Quit") { NSApp.terminate(nil) }
                .keyboardShortcut("q")
        }
        .buttonStyle(.borderless)
        .font(.callout)
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }
}
