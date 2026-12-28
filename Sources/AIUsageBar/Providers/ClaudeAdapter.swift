import Foundation

/// Reads Claude plan limits the same way Claude Code's `/usage` does:
/// with the OAuth login Claude Code already stored on this Mac.
///
/// VERIFY: the endpoint, beta header and response keys are undocumented.
/// If this breaks, check what your installed Claude Code version calls.
struct ClaudeAdapter: UsageAdapter {
    let provider: ProviderID = .claude

    /// Prefers a claude.ai sign-in (long-lived, includes per-model limits like Fable).
    /// Falls back to asking Claude Code itself with `claude -p /usage`, which makes no
    /// model call; Claude Code keeps its own login, and this app never reads it.
    func fetch() async throws -> ProviderSnapshot {
        do {
            return try await fetchFromWeb()
        } catch let webError {
            guard var snapshot = try? await fetchFromCLI() else { throw webError }
            // Say so when a sign-in lapses, rather than quietly showing less detail.
            if await WebSession.claude.connection == .expired {
                snapshot.signInHint = "Your claude.ai sign-in has expired"
            }
            return snapshot
        }
    }

    // MARK: - claude.ai

    func fetchFromWeb() async throws -> ProviderSnapshot {
        let session = await WebSession.claude
        try await session.prepare()
        let org = try await Self.organization(session: session, cookies: await session.cookies())
        guard let url = URL(string: "https://claude.ai/api/organizations/\(org.id)/usage") else {
            throw AdapterError.badResponse("Bad organization id")
        }
        let (status, body) = try await session.fetchInPage(url)
        // The session was accepted a moment ago, so a refusal here isn't about signing in.
        guard (200..<300).contains(status) else {
            throw AdapterError.badResponse("claude.ai didn't share usage for this account (HTTP \(status))")
        }

        let data = Data(body.utf8)
        Self.saveDebugCopy(data)
        let snapshot = try Self.snapshot(from: data, plan: org.plan)
        await session.saveCookies()
        return snapshot
    }

    private static func organization(
        session: WebSession,
        cookies: [HTTPCookie]
    ) async throws -> (id: String, plan: String?) {
        let data = try await session.read(URL(string: "https://claude.ai/api/organizations")!)
        let active = cookies.first { $0.name == "lastActiveOrg" }?.value
        guard let orgs = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]],
              let org = chooseOrganization(orgs, lastActive: active) else {
            throw AdapterError.badResponse("No Claude organization found")
        }
        guard let id = org["uuid"] as? String else {
            throw AdapterError.badResponse("Claude organization has no id")
        }

        let capabilities = (org["capabilities"] as? [String] ?? []).map { $0.lowercased() }
        let plan: String?
        if capabilities.contains(where: { $0.contains("team") }) {
            plan = "Team"
        } else if capabilities.contains(where: { $0.contains("max") }) {
            plan = "Max"
        } else if capabilities.contains(where: { $0.contains("pro") }) {
            plan = "Pro"
        } else {
            plan = nil
        }
        return (id, plan)
    }

    /// The organization you last had open on claude.ai, if known. Otherwise the first one
    /// with chat, because API-only organizations have no plan limits.
    static func chooseOrganization(_ orgs: [[String: Any]], lastActive: String?) -> [String: Any]? {
        orgs.first { ($0["uuid"] as? String) == lastActive }
            ?? orgs.first { ($0["capabilities"] as? [String] ?? []).contains("chat") }
            ?? orgs.first
    }

    // MARK: - Session key

    /// Accepts the bare value or a copied `sessionKey=…` cookie. nil if it isn't a session key.
    static func sessionKey(from pasted: String) -> String? {
        var key = pasted
        if let name = key.range(of: "sessionKey=") { key = String(key[name.upperBound...]) }
        key = String(key.prefix { $0 != ";" })
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'")))
        guard key.hasPrefix("sk-ant-sid"), !key.contains(where: \.isWhitespace) else { return nil }
        return key
    }

    /// Signs in with a pasted key, keeping the previous session if the key doesn't work.
    @MainActor
    static func signIn(withSessionKey pasted: String) async throws {
        guard let key = sessionKey(from: pasted) else {
            throw AdapterError.badResponse("That isn't a session key. It should start with sk-ant-sid.")
        }
        let session = WebSession.claude
        await session.restoreSavedCookiesIfNeeded()
        let previous = await session.importCookie(name: "sessionKey", value: key)
        do {
            _ = try await ClaudeAdapter().fetchFromWeb()
        } catch {
            await session.putBack(previous, name: "sessionKey")
            if case AdapterError.needsLogin = error {
                throw AdapterError.badResponse("claude.ai didn't accept that key. Copy a fresh one and try again.")
            }
            throw error
        }
    }

    // MARK: - Claude Code fallback (claude -p /usage)

    private static let cliCache = ReadingCache(lifetime: 20 * 60)

    /// Isolation for every `claude` call, from LimitBar: settings files and hooks off, no MCP
    /// servers, no transcript saved, private empty folder, allowlisted environment.
    private static let isolation = ["--restricted", "--strict-mcp-config", "--no-session-persistence",
                                    "--settings", #"{"disableAllHooks":true,"language":"English"}"#]

    private func fetchFromCLI() async throws -> ProviderSnapshot {
        if let cached = Self.cliCache.fresh() { return cached }
        let result = await Task.detached { Self.cliSnapshot() }.value
        let snapshot = try result.get()
        Self.cliCache.store(snapshot)
        return snapshot
    }

    private static func cliSnapshot() -> Result<ProviderSnapshot, AdapterError> {
        guard case .ok(let bin) = CLI.find("claude") else {
            return .failure(.needsLogin("Sign in to claude.ai to track Claude"))
        }
        guard let out = CLI.run(bin, ["-p", "/usage", "--output-format", "json", "--max-turns", "1"] + isolation,
                                timeout: 40) else {
            return .failure(.badResponse("Claude Code timed out"))
        }
        return snapshot(fromCLI: out.data)
    }

    /// Parses the JSON printed by `claude -p /usage --output-format json`.
    static func snapshot(fromCLI data: Data) -> Result<ProviderSnapshot, AdapterError> {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let text = obj["result"] as? String, !signedOutText(text) else {
            return .failure(.needsLogin("Sign in to claude.ai to track Claude"))
        }

        func line(_ title: String, _ label: String) -> UsageWindow? {
            let pattern = NSRegularExpression.escapedPattern(for: title)
                + #":\s*(\d+(?:\.\d+)?)%\s*used(?:\s*·\s*resets\s+([^(\n]+?)\s*\(([^)]+)\))?"#
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let r1 = Range(m.range(at: 1), in: text), let used = Double(text[r1]) else { return nil }
            var reset: Date?
            if let r2 = Range(m.range(at: 2), in: text), let r3 = Range(m.range(at: 3), in: text) {
                reset = parseReset(String(text[r2]), timeZone: String(text[r3]))
            }
            return UsageWindow(label: label, usedPercent: used, resetsAt: reset)
        }

        var windows = [line("Current session", "5-hour"), line("Current week (all models)", "Weekly")]
            .compactMap { $0 }
        if let regex = try? NSRegularExpression(pattern: #"Current week \(([^)]+)\)"#) {
            for m in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let r = Range(m.range(at: 1), in: text) else { continue }
                let model = String(text[r])
                if model != "all models", let w = line("Current week (\(model))", "Weekly \(model)") {
                    windows.append(w)
                }
            }
        }
        guard !windows.isEmpty else {
            return .failure(.badResponse("No plan limits in Claude Code's /usage"))
        }
        return .success(ProviderSnapshot(provider: .claude, windows: windows,
                                         note: "From Claude Code", updatedAt: Date()))
    }

    /// "Oct 21 at 9:10pm" / "Oct 24 at 11pm" in the given zone; the year is the next occurrence.
    private static func parseReset(_ s: String, timeZone: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: timeZone) ?? .current
        let year = Calendar.current.component(.year, from: Date())
        let clean = s.replacingOccurrences(of: " at ", with: " ").uppercased()
        for format in ["MMM d h:mma yyyy", "MMM d ha yyyy", "MMM d H:mm yyyy"] {
            f.dateFormat = format
            for y in [year, year + 1] {
                if let d = f.date(from: "\(clean) \(y)"), d > Date().addingTimeInterval(-86_400) { return d }
            }
        }
        return nil
    }

    // MARK: - Parsing

    static func snapshot(from data: Data, plan: String?) throws -> ProviderSnapshot {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw AdapterError.badResponse("Unexpected Claude usage format")
        }

        // Newer responses list every limit under "limits"; older ones use
        // top-level keys like "five_hour" / "seven_day_opus".
        var windows = limitsList(obj["limits"])
        if windows.isEmpty {
            var legacy = obj
            legacy["limits"] = nil
            collectWindows(legacy, key: nil, into: &windows)
        }
        windows.sort { (rank($0.label), $0.label) < (rank($1.label), $1.label) }

        guard !windows.isEmpty else {
            throw AdapterError.badResponse("No usage windows in Claude response")
        }
        return ProviderSnapshot(provider: .claude, planName: plan, windows: windows, updatedAt: Date())
    }

    /// Reads entries like
    /// {"group":"session","percent":3,"resets_at":…}
    /// {"group":"weekly","percent":0,"resets_at":…,"scope":{"model":{"display_name":"Fable"}}}
    private static func limitsList(_ any: Any?) -> [UsageWindow] {
        guard let items = any as? [[String: Any]] else { return [] }
        var out: [UsageWindow] = []
        for item in items {
            guard let used = JSONValue.double(item["percent"]) ?? JSONValue.double(item["utilization"]) else {
                continue
            }
            let group = ((item["group"] as? String) ?? (item["kind"] as? String) ?? "").lowercased()
            let scope = item["scope"] as? [String: Any]
            let model = (scope?["model"] as? [String: Any])?["display_name"] as? String

            var label: String
            switch group {
            case "session": label = "5-hour"
            case "weekly": label = "Weekly"
            case "": label = "Limit"
            default: label = group.replacingOccurrences(of: "_", with: " ").capitalized
            }
            if let model, !model.isEmpty { label += " \(model)" }
            guard !out.contains(where: { $0.label == label }) else { continue }

            out.append(UsageWindow(label: label, usedPercent: used, resetsAt: JSONValue.date(item["resets_at"])))
        }
        return out
    }

    /// "seven_day_fable" → "Weekly Fable", "five_hour_opus" → "5-hour Opus".
    static func label(forKey key: String) -> String {
        if key == "five_hour" { return "5-hour" }
        if key == "seven_day" { return "Weekly" }

        var prefix = ""
        var rest = key
        for (start, name) in [("seven_day", "Weekly"), ("weekly", "Weekly"), ("five_hour", "5-hour")]
        where rest.hasPrefix(start) {
            prefix = name
            rest = String(rest.dropFirst(start.count))
            break
        }
        let name = rest
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespaces)
            .capitalized
        return [prefix, name].filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func saveDebugCopy(_ data: Data) {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/AIUsageBar", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: dir.appendingPathComponent("claude-usage.json"))
    }

    /// Walks the response and turns every usage block into a row, wherever it sits:
    /// top-level keys like "seven_day_fable", or nested lists of per-model limits.
    private static func collectWindows(_ any: Any, key: String?, into out: inout [UsageWindow]) {
        if let dict = any as? [String: Any] {
            if let key, !key.contains("extra"),
               dict.keys.contains("utilization") || dict.keys.contains("resets_at") {
                let name = (dict["name"] as? String) ?? (dict["model"] as? String) ?? (dict["display_name"] as? String)
                let base = label(forKey: key)
                let rowLabel = name.map { base.hasPrefix("Weekly") ? "Weekly \($0.capitalized)" : "\(base) \($0.capitalized)" } ?? base
                if let w = window(dict, label: rowLabel), !out.contains(where: { $0.label == w.label }) {
                    out.append(w)
                }
                return
            }
            for (childKey, value) in dict {
                collectWindows(value, key: childKey, into: &out)
            }
        } else if let array = any as? [Any] {
            for value in array {
                collectWindows(value, key: key, into: &out)
            }
        }
    }

    /// A window with a reset time but no usage number (e.g. an unused Fable pool) counts as 0%.
    private static func window(_ dict: [String: Any], label: String) -> UsageWindow? {
        let reset = JSONValue.date(dict["resets_at"])
        guard let used = JSONValue.double(dict["utilization"]) ?? (reset != nil ? 0 : nil) else { return nil }
        return UsageWindow(label: label, usedPercent: used, resetsAt: reset)
    }

    private static func rank(_ label: String) -> Int {
        if label.hasPrefix("5-hour") { return 0 }
        if label == "Weekly" { return 1 }
        return 2
    }
}
