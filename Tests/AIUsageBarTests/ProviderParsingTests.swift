import XCTest
@testable import AIUsageBar

final class ProviderParsingTests: XCTestCase {
    private func data(_ json: String) -> Data { Data(json.utf8) }

    // MARK: - Claude

    func testClaudeLimitsList() throws {
        let snapshot = try ClaudeAdapter.snapshot(from: data("""
        {"limits":[
          {"group":"weekly","percent":12,"resets_at":"2030-01-05T00:00:00Z","scope":{"model":{"display_name":"Fable"}}},
          {"group":"weekly","percent":40.5,"resets_at":"2030-01-05T00:00:00Z"},
          {"group":"session","percent":3,"resets_at":"2030-01-01T05:00:00.123456Z"}
        ]}
        """), plan: "Max")
        XCTAssertEqual(snapshot.windows.map(\.label), ["5-hour", "Weekly", "Weekly Fable"])
        XCTAssertEqual(snapshot.windows.map(\.usedPercent), [3, 40.5, 12])
        XCTAssertTrue(snapshot.windows.allSatisfy { $0.resetsAt != nil })
        XCTAssertEqual(snapshot.planName, "Max")
    }

    func testClaudeOlderKeys() throws {
        let snapshot = try ClaudeAdapter.snapshot(from: data("""
        {"five_hour":{"utilization":20,"resets_at":"2030-01-01T05:00:00Z"},
         "seven_day":{"utilization":50,"resets_at":"2030-01-05T00:00:00Z"},
         "seven_day_opus":{"utilization":null,"resets_at":"2030-01-05T00:00:00Z"},
         "extra_usage":{"utilization":99}}
        """), plan: nil)
        XCTAssertEqual(snapshot.windows.map(\.label), ["5-hour", "Weekly", "Weekly Opus"])
        XCTAssertEqual(snapshot.windows.map(\.usedPercent), [20, 50, 0])
    }

    func testClaudeChangedFormatIsAnError() {
        XCTAssertThrowsError(try ClaudeAdapter.snapshot(from: data(#"{"something":"else"}"#), plan: nil))
        XCTAssertThrowsError(try ClaudeAdapter.snapshot(from: data("<html>"), plan: nil))
    }

    func testClaudeCodeUsageText() throws {
        let text = "Current session: 7% used · resets Oct 21 at 9:10pm (Europe/London)\\n"
            + "Current week (all models): 31% used · resets Oct 24 at 11pm (Europe/London)\\n"
            + "Current week (Fable): 2.5% used"
        let snapshot = try ClaudeAdapter.snapshot(fromCLI: data(#"{"result":"\#(text)"}"#)).get()
        XCTAssertEqual(snapshot.windows.map(\.label), ["5-hour", "Weekly", "Weekly Fable"])
        XCTAssertEqual(snapshot.windows.map(\.usedPercent), [7, 31, 2.5])
        XCTAssertNotNil(snapshot.windows[0].resetsAt)
        XCTAssertNotNil(snapshot.windows[1].resetsAt)
        XCTAssertNil(snapshot.windows[2].resetsAt)
    }

    func testClaudeCodeSignedOut() {
        let result = ClaudeAdapter.snapshot(fromCLI: data(#"{"result":"Not logged in · Please run /login"}"#))
        guard case .failure(.needsLogin) = result else { return XCTFail("\(result)") }
    }

    // MARK: - Codex

    func testCodexServerReply() throws {
        let snapshot = try CodexAdapter.snapshot(fromServer: [
            "rateLimits": [
                "planType": "plus",
                "primary": ["usedPercent": 25, "windowDurationMins": 300, "resetsAt": 1_893_456_000],
                "secondary": ["usedPercent": 60, "windowDurationMins": 10_080],
            ] as [String: Any],
            "rateLimitResetCredits": ["credits": [
                ["status": "available", "expiresAt": 1_893_456_000] as [String: Any],
                ["status": "used", "expiresAt": 1_893_456_000],
            ]],
        ]).get()
        XCTAssertEqual(snapshot.planName, "ChatGPT Plus")
        XCTAssertEqual(snapshot.windows.map(\.label), ["5-hour", "Weekly"])
        XCTAssertEqual(snapshot.windows.map(\.usedPercent), [25, 60])
        XCTAssertEqual(snapshot.windows[0].resetsAt, Date(timeIntervalSince1970: 1_893_456_000))
        XCTAssertTrue(snapshot.note?.hasPrefix("1 free full reset available") ?? false)
    }

    func testCodexServerReplyWithoutLimits() {
        guard case .failure(.badResponse) = CodexAdapter.snapshot(fromServer: [:]) else { return XCTFail() }
    }

    func testCodexClearsExpiredLiveWindow() {
        let past = Date().addingTimeInterval(-3600)
        let window = CodexAdapter.normalizedWindow(label: "Weekly", usedPercent: 15, resetsAt: past)
        XCTAssertEqual(window.usedPercent, 0)
        XCTAssertNil(window.resetsAt)
    }

    func testCodexSessionLogUsesNewestReadingAndItsPlan() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = """
        {"timestamp":"2025-01-01T00:00:00Z","payload":{"rate_limits":{"primary":{"used_percent":1,"window_minutes":300}}}}
        {"timestamp":"2025-01-02T00:00:00Z","payload":{"rate_limits":{"plan_type":"pro","primary":{"used_percent":44,"window_minutes":300,"resets_at":4102444800},"secondary":{"used_percent":90,"window_minutes":10080,"resets_in_seconds":60}}}}
        {"timestamp":"2025-01-02T00:00:01Z","payload":{"type":"other"}}
        """
        try log.write(to: dir.appendingPathComponent("a.jsonl"), atomically: true, encoding: .utf8)

        let snapshot = try XCTUnwrap(CodexAdapter().logsSnapshot(in: dir))
        XCTAssertEqual(snapshot.planName, "ChatGPT Pro")
        // The weekly window rolled over after the log was written, so it counts as 0.
        XCTAssertEqual(snapshot.windows.map(\.usedPercent), [44, 0])
        XCTAssertEqual(snapshot.updatedAt, JSONValue.date("2025-01-02T00:00:00Z"))
    }

    // MARK: - Antigravity

    func testAntigravityCLI() throws {
        let snapshot = try XCTUnwrap(AntigravityAdapter.snapshot(fromCLI: data("""
        {"command":{"data":{"groups":[
          {"name":"Argon models","buckets":[
            {"window":"weekly","remaining_fraction":0.9,"reset_time":"2030-01-05T00:00:00Z"},
            {"window":"5h","remaining_fraction":0.25,"reset_time":"2030-01-01T05:00:00Z"}]},
          {"name":"Other","buckets":[{"window":"5h","remaining_fraction":0}]}
        ]}}}
        """)))
        XCTAssertEqual(snapshot.windows.map(\.label), ["5-hour Argon", "Weekly Argon"])
        XCTAssertEqual(snapshot.windows[0].usedPercent, 75, accuracy: 0.001)
        XCTAssertEqual(snapshot.windows[1].usedPercent, 10, accuracy: 0.001)
        XCTAssertNil(AntigravityAdapter.snapshot(fromCLI: data("{}")))
    }

    func testAntigravityAppCombinesVariants() throws {
        let snapshot = try AntigravityAdapter.snapshot(from: data("""
        {"userStatus":{"planName":"Pro","models":[
          {"label":"Argon (High)","quotaInfo":{"remainingFraction":0.4,"resetTime":"2100-01-01T00:00:00Z"}},
          {"label":"Argon (Low)","quotaInfo":{"remainingFraction":0.6,"resetTime":"2100-01-01T00:00:00Z"}}
        ]}}
        """))
        XCTAssertEqual(snapshot.windows.map(\.label), ["Weekly Argon"])
        XCTAssertEqual(snapshot.windows[0].usedPercent, 60, accuracy: 0.001)
        XCTAssertThrowsError(try AntigravityAdapter.snapshot(from: data("{}")))
    }

    // MARK: - Grok

    func testGrok() throws {
        let usage = try JSONDecoder().decode(GrokUsageStatus.self, from: data("""
        {"availability":"available","monthlyUsage":{"usedCents":54},
         "weeklyIncludedUsage":{"usedCents":250,"budgetCents":1000,"resetsAt":"2030-01-05T00:00:00Z"}}
        """))
        let snapshot = try GrokAdapter.snapshot(from: usage)
        XCTAssertEqual(snapshot.windows.map(\.usedPercent), [25])
        XCTAssertTrue(snapshot.note?.contains("$0.54") ?? false)
    }

    func testGrokWithoutBudgetIsAnError() throws {
        let usage = try JSONDecoder().decode(GrokUsageStatus.self, from: data("{}"))
        XCTAssertThrowsError(try GrokAdapter.snapshot(from: usage))
    }
}
