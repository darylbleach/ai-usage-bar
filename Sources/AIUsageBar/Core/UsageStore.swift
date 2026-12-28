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
    @ObservationIgnored private var attempts: [ProviderID: Int] = [:]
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
                Task { await self?.refresh([login.provider]) }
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
        await refresh(ProviderID.allCases)
        lastRefresh = Date()
        isRefreshing = false
        updater.check()
    }

    /// Refreshes some services now, even during a full refresh, so a new sign-in shows at once.
    func refresh(_ providers: [ProviderID]) async {
        await withTaskGroup(of: Void.self) { group in
            for adapter in adapters where providers.contains(adapter.provider) {
                group.addTask { await self.update(adapter) }
            }
        }
    }

    /// Rechecks cards that are waiting for a sign-in, which may have happened outside the app.
    func refreshSignedOut() async {
        await refresh(snapshots.values.filter(\.needsSignIn).map(\.provider))
    }

    private func update(_ adapter: any UsageAdapter) async {
        let provider = adapter.provider
        let attempt = (attempts[provider] ?? 0) + 1
        attempts[provider] = attempt
        var snap = await UsageStore.safeFetch(adapter)
        // A newer attempt, such as one made right after signing in, has the better answer.
        guard attempts[provider] == attempt else { return }

        // On a failed fetch, keep the last good numbers visible alongside the warning.
        if snap.status != .ok, snap.windows.isEmpty,
           let old = snapshots[provider], !old.windows.isEmpty {
            snap.windows = old.windows
            snap.updatedAt = old.updatedAt
            snap.planName = snap.planName ?? old.planName
        }
        snapshots[provider] = snap
        notifier.check([snap])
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
