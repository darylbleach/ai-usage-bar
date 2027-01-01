import Foundation

/// Reads per-model quota from the local language server Antigravity runs while open.
///
/// How it works:
/// 1. Find the Antigravity language_server process and its --csrf_token argument.
/// 2. Find the TCP ports that process listens on (lsof).
/// 3. POST GetUserStatus to it, the same call Antigravity's own UI makes.
///
/// VERIFY: the process name, RPC path and response fields are undocumented.
/// Every successful response is saved to ~/Library/Logs/AIUsageBar/ for checking.
struct AntigravityAdapter: UsageAdapter {
    let provider: ProviderID = .antigravity

    /// Model families to show. Each becomes one row, combining its
    /// High/Low/Medium variants (they share a quota). Add names to track more.
    static let trackedModels = ["Argon"]

    private static let rpcPath = "/exa.language_server_pb.LanguageServerService/GetUserStatus"
    private static let requestBody =
        #"{"metadata":{"ideName":"antigravity","extensionName":"antigravity","locale":"en"}}"#

    private static let cliCache = ReadingCache(lifetime: 10 * 60)
    private static let cliAttempts = Throttle(interval: 10 * 60)

    /// Prefers the Antigravity CLI (`agy -p /quota`, sandboxed, no model call): works without
    /// the app open and says which limits are 5-hour vs weekly. Falls back to the running app.
    func fetch() async throws -> ProviderSnapshot {
        if let cached = Self.cliCache.fresh() { return cached }
        var cliNote: String?
        if Self.cliAttempts.allow() {
            switch await Task.detached(operation: { Self.cliSnapshotResult() }).value {
            case .success(let snapshot):
                Self.cliCache.store(snapshot)
                return snapshot
            case .failure(let reason):
                cliNote = reason
            }
        } else {
            cliNote = "Antigravity CLI checks run at most every 10 minutes"
        }

        do {
            return try await fetchFromApp()
        } catch {
            if let cliNote {
                throw AdapterError.notConfigured("\(cliNote). Open Antigravity or sign in to the agy CLI")
            }
            throw error
        }
    }

    enum CLISnapshotResult: Sendable {
        case success(ProviderSnapshot)
        case failure(String)
    }

    /// nil when agy isn't installed, isn't signed in, or reports no tracked model.
    private static func cliSnapshot() -> ProviderSnapshot? {
        if case .success(let s) = cliSnapshotResult() { return s }
        return nil
    }

    private static func cliSnapshotResult() -> CLISnapshotResult {
        switch CLI.find("agy") {
        case .missing:
            return .failure("Antigravity CLI (agy) not found on PATH")
        case .untrusted:
            return .failure("Antigravity CLI path failed the trust check")
        case .ok(let bin):
            guard let box = Sandbox.wrap(.antigravity, bin, ["-p", "/quota", "--output-format", "json", "--print-timeout", "30s"]) else {
                return .failure("Can't run agy in the sandbox (cli.sb missing?)")
            }
            guard let out = CLI.run(box.argv[0], Array(box.argv.dropFirst()), timeout: 40, extraEnv: box.env, envFor: box.binary) else {
                return .failure("agy didn't answer (try signing in with agy)")
            }
            guard let snapshot = snapshot(fromCLI: out.data) else {
                return .failure("agy returned no \(trackedModels.joined(separator: ", ")) quota")
            }
            return .success(snapshot)
        }
    }

    /// Parses the JSON printed by `agy -p /quota --output-format json`.
    static func snapshot(fromCLI json: Data) -> ProviderSnapshot? {
        guard let obj = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any],
              let data = (obj["command"] as? [String: Any])?["data"] as? [String: Any],
              let groups = data["groups"] as? [[String: Any]] else { return nil }

        var windows: [UsageWindow] = []
        for group in groups {
            let groupName = group["name"] as? String ?? ""
            guard let tracked = trackedModels.first(where: { groupName.localizedCaseInsensitiveContains($0) }) else {
                continue
            }
            for bucket in group["buckets"] as? [[String: Any]] ?? [] {
                guard let remaining = JSONValue.double(bucket["remaining_fraction"]),
                      remaining.isFinite, (0...1).contains(remaining) else { continue }
                let fiveHour = (bucket["window"] as? String) == "5h"
                let label = fiveHour ? "5-hour \(tracked)" : "Weekly \(tracked)"
                guard !windows.contains(where: { $0.label == label }) else { continue }
                windows.append(UsageWindow(label: label, usedPercent: (1 - remaining) * 100,
                                           resetsAt: JSONValue.date(bucket["reset_time"])))
            }
        }
        guard !windows.isEmpty else { return nil }
        return ProviderSnapshot(provider: .antigravity, windows: windows.sorted { $0.label < $1.label },
                                note: "From the Antigravity CLI", updatedAt: Date())
    }

    private func fetchFromApp() async throws -> ProviderSnapshot {
        let server = try await Task.detached { try Self.findLanguageServer() }.value
        let ports = await Task.detached { Self.listeningPorts(pid: server.pid) }.value
        guard !ports.isEmpty else {
            throw AdapterError.badResponse("Antigravity is open but its local port wasn't found")
        }

        var data: Data?
        var lastError: Error = AdapterError.badResponse("Antigravity didn't answer")
        search: for port in ports {
            for scheme in ["https", "http"] {
                do {
                    data = try await Self.getUserStatus(scheme: scheme, port: port, csrf: server.csrfToken)
                    break search
                } catch {
                    lastError = error
                }
            }
        }
        guard let data else { throw lastError }

        Self.saveDebugCopy(data)
        return try Self.snapshot(from: data)
    }

    // MARK: - Process discovery

    private struct LanguageServer: Sendable {
        let pid: Int32
        let csrfToken: String
    }

    private static func findLanguageServer() throws -> LanguageServer {
        let output = (try? run("/bin/ps", ["-axww", "-o", "pid=", "-o", "command="])) ?? ""
        for line in output.split(separator: "\n") {
            let lower = line.lowercased()
            guard lower.contains("language_server"), lower.contains("antigravity") else { continue }

            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let space = trimmed.firstIndex(of: " "),
                  let pid = Int32(String(trimmed[..<space])) else { continue }
            let command = String(trimmed[space...])
            guard let token = argument("--csrf_token", in: command) else { continue }
            return LanguageServer(pid: pid, csrfToken: token)
        }
        throw AdapterError.notConfigured("Open Antigravity to update quota")
    }

    private static func argument(_ name: String, in command: String) -> String? {
        let pattern = NSRegularExpression.escapedPattern(for: name) + #"(?:=|\s+)(\S+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)),
              let range = Range(match.range(at: 1), in: command) else { return nil }
        return String(command[range])
    }

    private static func listeningPorts(pid: Int32) -> [Int] {
        guard let output = try? run("/usr/sbin/lsof", ["-nP", "-a", "-iTCP", "-sTCP:LISTEN", "-p", "\(pid)"]),
              let regex = try? NSRegularExpression(pattern: #":(\d+) \(LISTEN\)"#) else { return [] }
        var ports: [Int] = []
        for match in regex.matches(in: output, range: NSRange(output.startIndex..., in: output)) {
            if let range = Range(match.range(at: 1), in: output),
               let port = Int(output[range]), !ports.contains(port) {
                ports.append(port)
            }
        }
        return ports
    }

    private static func run(_ path: String, _ args: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Request

    private static func getUserStatus(scheme: String, port: Int, csrf: String) async throws -> Data {
        guard let url = URL(string: "\(scheme)://127.0.0.1:\(port)\(rpcPath)") else {
            throw AdapterError.badResponse("Bad local URL")
        }
        var request = URLRequest(url: url, timeoutInterval: 4)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue(csrf, forHTTPHeaderField: "X-Codeium-Csrf-Token")
        request.httpBody = Data(requestBody.utf8)

        let (data, response) = try await LocalhostSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AdapterError.badResponse("No response from Antigravity")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw AdapterError.badResponse("Antigravity returned HTTP \(http.statusCode)")
        }
        return data
    }

    // MARK: - Parsing

    static func snapshot(from data: Data) throws -> ProviderSnapshot {
        guard let json = try? JSONSerialization.jsonObject(with: data) else {
            throw AdapterError.badResponse("Antigravity sent something that isn't JSON")
        }

        var quotas: [UsageWindow] = []
        collectQuotas(json, into: &quotas)
        guard !quotas.isEmpty else {
            throw AdapterError.badResponse("No model quotas found. Response saved to ~/Library/Logs/AIUsageBar")
        }

        let windows = trackedModels.compactMap { name in
            combinedWindow(named: name, from: quotas)
        }
        guard !windows.isEmpty else {
            let names = trackedModels.joined(separator: ", ")
            throw AdapterError.badResponse("\(names) not found in Antigravity's quota")
        }

        let plan = JSONValue.find(key: "planName", in: json) as? String
        return ProviderSnapshot(
            provider: .antigravity,
            planName: plan,
            windows: windows,
            note: "Updates while Antigravity is open",
            updatedAt: Date()
        )
    }

    /// Merges every variant whose label contains `name` into one row:
    /// highest usage, soonest reset. A reset more than a day away is treated as weekly.
    private static func combinedWindow(named name: String, from quotas: [UsageWindow]) -> UsageWindow? {
        let matches = quotas.filter { $0.label.localizedCaseInsensitiveContains(name) }
        guard let used = matches.map(\.usedPercent).max() else { return nil }
        let reset = matches.compactMap(\.resetsAt).min()
        let isWeekly = reset.map { $0.timeIntervalSinceNow > 86_400 } ?? false
        return UsageWindow(label: isWeekly ? "Weekly \(name)" : name, usedPercent: used, resetsAt: reset)
    }

    /// Finds every object with a `quotaInfo` block (one per model), anywhere in the response.
    private static func collectQuotas(_ any: Any, into out: inout [UsageWindow]) {
        if let dict = any as? [String: Any] {
            if let quota = dict["quotaInfo"] as? [String: Any] {
                let label = (dict["label"] as? String)
                    ?? (dict["modelName"] as? String)
                    ?? (dict["model"] as? String)
                    ?? "Model"
                // Protobuf JSON omits zero values, so a missing fraction means none left.
                let remaining = min(max(JSONValue.double(quota["remainingFraction"]) ?? 0, 0), 1)
                if !out.contains(where: { $0.label == label }) {
                    out.append(UsageWindow(
                        label: label,
                        usedPercent: (1 - remaining) * 100,
                        resetsAt: JSONValue.date(quota["resetTime"])
                    ))
                }
            }
            for value in dict.values { collectQuotas(value, into: &out) }
        } else if let array = any as? [Any] {
            for value in array { collectQuotas(value, into: &out) }
        }
    }

    private static func saveDebugCopy(_ data: Data) {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/AIUsageBar", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: dir.appendingPathComponent("antigravity-user-status.json"))
    }
}

/// Antigravity's local server uses a self-signed certificate.
/// Trust it only for 127.0.0.1 / localhost, never for anything else.
private final class LocalhostTrust: NSObject, URLSessionDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        if space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           ["127.0.0.1", "localhost"].contains(space.host),
           let trust = space.serverTrust {
            return (.useCredential, URLCredential(trust: trust))
        }
        return (.performDefaultHandling, nil)
    }
}

private enum LocalhostSession {
    static let shared = URLSession(configuration: .ephemeral, delegate: LocalhostTrust(), delegateQueue: nil)
}
