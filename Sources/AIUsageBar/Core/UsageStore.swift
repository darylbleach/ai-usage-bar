import Foundation
import Observation

@MainActor
@Observable
final class UsageStore {
    var snapshots: [ProviderID: ProviderSnapshot]
    var lastRefresh: Date?
    var isRefreshing = false
    let updater = Updater()
    let notifier = UsageNotifier()

    @ObservationIgnored private let adapters: [any UsageAdapter]
    @ObservationIgnored private var pollTask: Task<Void, Never>?

    init(adapters: [any UsageAdapter] = [
        ClaudeAdapter(),
        CodexAdapter(),
        AntigravityAdapter(),
        GrokAdapter(),
    ]) {
        self.adapters = adapters
        self.snapshots = Dictionary(uniqueKeysWithValues: ProviderID.allCases.map { ($0, .loading($0)) })

        for login in [WebLoginWindow.grok, WebLoginWindow.claude] {
            login.onClose = { [weak self] in
                Task { await self?.refresh() }
            }
        }
        startPolling()
    }

    func startPolling(every interval: Duration = .seconds(180)) {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: interval)
            }
        }
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true

        let adapters = self.adapters
        let results = await withTaskGroup(of: ProviderSnapshot.self, returning: [ProviderSnapshot].self) { group in
            for adapter in adapters {
                group.addTask { await UsageStore.safeFetch(adapter) }
            }
            var out: [ProviderSnapshot] = []
            for await snapshot in group { out.append(snapshot) }
            return out
        }

        for var snap in results {
            // On a failed fetch, keep the last good numbers visible alongside the warning.
            if snap.status != .ok, snap.windows.isEmpty,
               let old = snapshots[snap.provider], !old.windows.isEmpty {
                snap.windows = old.windows
                snap.updatedAt = old.updatedAt
                snap.planName = snap.planName ?? old.planName
            }
            snapshots[snap.provider] = snap
        }
        notifier.check(results)

        lastRefresh = Date()
        isRefreshing = false
        updater.check()
    }

    /// One entry per provider with data: its most-used current window.
    var menuBarItems: [MenuBarItem] {
        ProviderID.allCases.compactMap { p in
            guard let snap = snapshots[p], !snap.windows.isEmpty else { return nil }
            let dimmed = snap.updatedAt.map { Date().timeIntervalSince($0) > 45 * 60 } ?? true

            let current = snap.windows.filter { !$0.hasReset }
            guard let peak = current.max(by: { $0.usedPercent < $1.usedPercent }) else {
                return MenuBarItem(provider: p, text: "—", dimmed: dimmed)
            }
            let percent = Int(peak.usedPercent.rounded())
            let text = "\(percent)"
                + (peak.label.hasPrefix("Weekly") ? "ʷ" : "")
                + (percent >= 90 ? "!" : "")
            return MenuBarItem(provider: p, text: text, dimmed: dimmed)
        }
    }

    nonisolated private static func safeFetch(_ adapter: any UsageAdapter) async -> ProviderSnapshot {
        do {
            return try await adapter.fetch()
        } catch let error as AdapterError {
            switch error {
            case .needsLogin(let m): return ProviderSnapshot(provider: adapter.provider, status: .needsLogin(m))
            case .notConfigured(let m): return ProviderSnapshot(provider: adapter.provider, status: .notConfigured(m))
            case .badResponse(let m): return ProviderSnapshot(provider: adapter.provider, status: .failed(m))
            }
        } catch {
            return ProviderSnapshot(provider: adapter.provider, status: .failed(error.localizedDescription))
        }
    }
}
