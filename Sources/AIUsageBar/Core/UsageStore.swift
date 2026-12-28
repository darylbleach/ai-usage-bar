import AppKit
import Network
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
    @ObservationIgnored private var failures: [ProviderID: Int] = [:]
    @ObservationIgnored private var refreshStarted = Date.distantPast
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private let network = NWPathMonitor()
    @ObservationIgnored private var wasOffline = false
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
        watchForReconnection()
    }

    /// Without this, waking the Mac shows old numbers or an error until the next poll.
    private func watchForReconnection() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshAfterReconnecting() }
        }
        network.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in self?.networkChanged(online: online) }
        }
        network.start(queue: .main)
    }

    private func networkChanged(online: Bool) {
        if online && wasOffline { refreshAfterReconnecting() }
        wasOffline = !online
    }

    /// Waits a few seconds, because Wi-Fi is rarely usable the moment the Mac wakes.
    private func refreshAfterReconnecting() {
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            await self?.refresh(ProviderID.allCases)
        }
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
        // One stuck request mustn't stop every later refresh.
        guard !isRefreshing || Date().timeIntervalSince(refreshStarted) > 150 else { return }
        isRefreshing = true
        refreshStarted = Date()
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
        let fetched = await UsageStore.safeFetch(adapter)
        // A newer attempt, such as one made right after signing in, has the better answer.
        guard attempts[provider] == attempt else { return }

        snapshots[provider] = Self.merge(fetched, over: snapshots[provider])
        notifier.check([fetched])
        if let session = WebLoginWindow.forProvider(provider)?.session {
            notifier.checkSignIn(provider, connection: session.connection)
            retrySoon(provider, failed: fetched.isFailure)
        }
    }

    /// Tries a website again after 30 and 60 seconds, then leaves it to the normal polling.
    private func retrySoon(_ provider: ProviderID, failed: Bool) {
        let count = failed ? (failures[provider] ?? 0) + 1 : 0
        failures[provider] = count
        guard (1...2).contains(count) else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(30 * count))
            guard let self, self.failures[provider] == count else { return }
            await self.refresh([provider])
        }
    }

    /// After a failed fetch, keeps the last good numbers. The warning only appears once they're
    /// over 10 minutes old; until then a brief failure isn't worth your attention.
    static func merge(_ new: ProviderSnapshot, over old: ProviderSnapshot?, now: Date = Date()) -> ProviderSnapshot {
        guard new.status != .ok, new.windows.isEmpty, let old, !old.windows.isEmpty else { return new }
        if new.isFailure, old.status == .ok, let updated = old.updatedAt, now.timeIntervalSince(updated) < 10 * 60 {
            return old
        }
        var merged = new
        merged.windows = old.windows
        merged.updatedAt = old.updatedAt
        merged.planName = new.planName ?? old.planName
        return merged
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
