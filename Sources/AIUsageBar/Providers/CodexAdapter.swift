import Foundation

/// ChatGPT-plan limits for Codex, from two sources:
/// 1. Live: the Codex CLI's own app server (`codex app-server` → `account/rateLimits/read`),
///    run in the sandbox, at most every 10 minutes. Uses Codex's own sign-in; this app never
///    reads its credentials. (Approach from LimitBar.)
/// 2. Free: the rate-limit lines Codex writes to ~/.codex/sessions on every prompt.
/// Whichever is newer wins.
struct CodexAdapter: UsageAdapter {
    let provider: ProviderID = .codex

    private static let serverCache = ReadingCache(lifetime: 10 * 60)

    private var codexHome: URL {
        if let env = ProcessInfo.processInfo.environment["CODEX_HOME"], !env.isEmpty {
            return URL(fileURLWithPath: env)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    }

    func fetch() async throws -> ProviderSnapshot {
        let fromLogs = logsSnapshot()
        if let logs = fromLogs, let at = logs.updatedAt, Date().timeIntervalSince(at) < 10 * 60 {
            return logs
        }

        if let cached = Self.serverCache.fresh() { return cached }
        let live = await Task.detached { Self.serverSnapshot() }.value
        switch live {
        case .success(let snapshot):
            Self.serverCache.store(snapshot)
            return snapshot
        case .failure(let error):
            if let logs = fromLogs { return logs }
            throw error
        }
    }

    // MARK: - Live (codex app-server)

    private static func serverSnapshot() -> Result<ProviderSnapshot, AdapterError> {
        guard case .ok(let bin) = CLI.find("codex") else {
            return .failure(.notConfigured("Codex CLI not found"))
        }
        guard let box = Sandbox.wrap(.codex, bin, ["app-server"]) else {
            return .failure(.badResponse("Sandbox unavailable, Codex not run"))
        }
        switch CLI.rpc(box.argv, binary: box.binary,
                       initialize: ["clientInfo": ["name": "aiusagebar", "version": "1"]],
                       notify: "initialized", method: "account/rateLimits/read", extraEnv: box.env) {
        case .failed(let message):
            return .failure(signedOutText(message)
                ? .needsLogin("Run codex login in Terminal")
                : .badResponse("Codex gave no limits"))
        case .ok(let result):
            guard let limits = result["rateLimits"] as? [String: Any] else {
                return .failure(.badResponse("Codex gave no limits"))
            }
            let windows = ["primary", "secondary"].compactMap { key -> UsageWindow? in
                guard let w = limits[key] as? [String: Any],
                      let used = JSONValue.double(w["usedPercent"]) else { return nil }
                return Self.normalizedWindow(
                    label: label(forMinutes: JSONValue.double(w["windowDurationMins"])),
                    usedPercent: used,
                    resetsAt: JSONValue.date(w["resetsAt"])
                )
            }
            guard !windows.isEmpty else { return .failure(.badResponse("Codex gave no limits")) }

            let plan = (limits["planType"] as? String).map { "ChatGPT \($0.capitalized)" }
            let credits = ((result["rateLimitResetCredits"] as? [String: Any])?["credits"] as? [[String: Any]] ?? [])
                .filter { ($0["status"] as? String) == "available" }
                .compactMap { JSONValue.date($0["expiresAt"]) }
                .sorted()
            var note: String?
            if let next = credits.first {
                note = "\(credits.count) free full reset\(credits.count == 1 ? "" : "s") available, next expires \(ResetFormat.string(next))"
            }
            return .success(ProviderSnapshot(provider: .codex, planName: plan, windows: windows, note: note, updatedAt: Date()))
        }
    }

    // MARK: - Free (session logs)

    private func logsSnapshot() -> ProviderSnapshot? {
        let sessions = codexHome.appendingPathComponent("sessions")
        guard FileManager.default.fileExists(atPath: sessions.path) else { return nil }

        for file in newestLogs(in: sessions, limit: 8) {
            guard let found = lastRateLimits(in: file) else { continue }
            let windows = ["primary", "secondary"].compactMap {
                window(found.limits[$0], observedAt: found.timestamp)
            }
            if windows.isEmpty { continue }
            return ProviderSnapshot(
                provider: .codex,
                planName: planName(),
                windows: windows,
                note: "From your last Codex session",
                updatedAt: found.timestamp
            )
        }
        return nil
    }

    // MARK: - Log parsing

    private func newestLogs(in dir: URL, limit: Int) -> [URL] {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: keys) else {
            return []
        }
        var files: [(url: URL, date: Date)] = []
        for case let url as URL in enumerator where url.pathExtension == "jsonl" {
            files.append((url, modificationDate(url)))
        }
        return files.sorted { $0.date > $1.date }.prefix(limit).map { $0.url }
    }

    private func lastRateLimits(in file: URL) -> (limits: [String: Any], timestamp: Date)? {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n").reversed() where line.contains("\"rate_limits\"") {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)),
                  let limits = JSONValue.find(key: "rate_limits", in: obj) as? [String: Any] else { continue }
            let ts = JSONValue.date((obj as? [String: Any])?["timestamp"]) ?? modificationDate(file)
            return (limits, ts)
        }
        return nil
    }

    private func window(_ any: Any?, observedAt: Date) -> UsageWindow? {
        guard let dict = any as? [String: Any],
              let used = JSONValue.double(dict["used_percent"]) else { return nil }

        var reset = JSONValue.date(dict["resets_at"])
        if reset == nil, let secs = JSONValue.double(dict["resets_in_seconds"]) {
            reset = observedAt.addingTimeInterval(secs)
        }
        return Self.normalizedWindow(
            label: Self.label(forMinutes: JSONValue.double(dict["window_minutes"])),
            usedPercent: used,
            resetsAt: reset
        )
    }

    /// If the rolling window has ended, treat usage as cleared (same rule for live and log readings).
    static func normalizedWindow(label: String, usedPercent: Double, resetsAt: Date?) -> UsageWindow {
        var used = usedPercent
        var reset = resetsAt
        if let r = reset, r < Date() {
            used = 0
            reset = nil
        }
        return UsageWindow(label: label, usedPercent: used, resetsAt: reset)
    }

    static func label(forMinutes minutes: Double?) -> String {
        guard let m = minutes else { return "Limit" }
        if (290...310).contains(m) { return "5-hour" }
        if (10_000...10_100).contains(m) { return "Weekly" }
        if m >= 1440 { return "\(Int(m / 1440))-day" }
        return "\(Int(m / 60))-hour"
    }

    private func modificationDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    // MARK: - Plan name

    private func planName() -> String? {
        let url = codexHome.appendingPathComponent("auth.json")
        guard let data = try? Data(contentsOf: url),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let tokens = obj["tokens"] as? [String: Any],
              let idToken = tokens["id_token"] as? String,
              let claims = JWT.payload(idToken),
              let auth = claims["https://api.openai.com/auth"] as? [String: Any],
              let plan = auth["chatgpt_plan_type"] as? String else { return nil }
        return "ChatGPT \(plan.capitalized)"
    }
}
