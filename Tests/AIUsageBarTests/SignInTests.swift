import WebKit
import XCTest
@testable import AIUsageBar

final class SignInTests: XCTestCase {
    private func cookie(_ name: String, _ value: String, expires: Date? = nil) throws -> HTTPCookie {
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name, .value: value, .domain: ".claude.ai", .path: "/",
        ]
        properties[.expires] = expires
        return try XCTUnwrap(HTTPCookie(properties: properties))
    }

    func testRestoresLoginEvenWhenOtherCookiesSurvived() throws {
        let now = Date()
        let saved = [
            try cookie("sessionKey", "saved"),
            try cookie("lastActiveOrg", "old"),
            try cookie("stale", "x", expires: now.addingTimeInterval(-60)),
        ]
        let current = [try cookie("lastActiveOrg", "new")]
        let restored = WebSession.cookiesToRestore(saved: saved, current: current, now: now)
        XCTAssertEqual(restored.map(\.name), ["sessionKey"])
    }

    func testDomainMatching() {
        XCTAssertTrue(WebSession.host(".claude.ai", isIn: "claude.ai"))
        XCTAssertTrue(WebSession.host("www.claude.ai", isIn: "claude.ai"))
        XCTAssertFalse(WebSession.host("notclaude.ai", isIn: "claude.ai"))
    }

    func testSessionKeyFormats() {
        for pasted in ["sk-ant-sid01-abc", "  \"sk-ant-sid01-abc\"\n", "a=b; sessionKey=sk-ant-sid01-abc; c=d"] {
            XCTAssertEqual(ClaudeAdapter.sessionKey(from: pasted), "sk-ant-sid01-abc", pasted)
        }
        for pasted in ["", "hello", "sk-ant-api03-abc", "sk-ant-sid01 abc"] {
            XCTAssertNil(ClaudeAdapter.sessionKey(from: pasted), pasted)
        }
    }

    func testEmailLinkMustBeClaude() {
        let domains = ["claude.ai", "claude.com"]
        XCTAssertNotNil(WebLoginWindow.emailLink(from: " https://claude.ai/magic-link#abc\n", domains: domains))
        for text in ["", "123456", "http://claude.ai/x", "https://claude.ai.example.com/x"] {
            XCTAssertNil(WebLoginWindow.emailLink(from: text, domains: domains), text)
        }
    }

    func testOrganizationChoice() {
        let orgs: [[String: Any]] = [
            ["uuid": "api", "capabilities": ["api"]],
            ["uuid": "personal", "capabilities": ["chat", "claude_pro"]],
        ]
        XCTAssertEqual(ClaudeAdapter.chooseOrganization(orgs, lastActive: nil)?["uuid"] as? String, "personal")
        XCTAssertEqual(ClaudeAdapter.chooseOrganization(orgs, lastActive: "api")?["uuid"] as? String, "api")
        XCTAssertNil(ClaudeAdapter.chooseOrganization([], lastActive: nil))
    }

    func testCodexScriptQuotesPaths() {
        let script = CodexSignIn.script(argv: ["/Users/o'neil/my bin/codex"], path: "/usr/bin:/bin")
        XCTAssertTrue(script.contains(#"exec '/Users/o'\''neil/my bin/codex' 'login'"#), script)
        XCTAssertTrue(script.contains("PATH='/usr/bin:/bin'"), script)
    }

    @MainActor
    func testBriefFailuresStayQuiet() {
        let now = Date()
        func good(minutesOld: Double) -> ProviderSnapshot {
            ProviderSnapshot(provider: .claude, windows: [UsageWindow(label: "Weekly", usedPercent: 40)],
                             updatedAt: now.addingTimeInterval(-minutesOld * 60))
        }
        let failed = ProviderSnapshot(provider: .claude, status: .failed("offline"))
        let signedOut = ProviderSnapshot(provider: .claude, status: .needsLogin("expired"))

        XCTAssertEqual(UsageStore.merge(failed, over: good(minutesOld: 3), now: now).status, .ok)
        XCTAssertEqual(UsageStore.merge(failed, over: good(minutesOld: 11), now: now).status, .failed("offline"))
        XCTAssertEqual(UsageStore.merge(failed, over: good(minutesOld: 11), now: now).windows.count, 1)
        // A lapsed sign-in needs you, so it's never hidden.
        XCTAssertEqual(UsageStore.merge(signedOut, over: good(minutesOld: 3), now: now).status, .needsLogin("expired"))
        XCTAssertEqual(UsageStore.merge(failed, over: nil, now: now).status, .failed("offline"))
    }

    @MainActor
    func testPopUpsOpenAndClose() async throws {
        _ = NSApplication.shared
        let login = WebLoginWindow.claude
        let page = WKWebView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        page.uiDelegate = login
        page.loadHTMLString("<script>const p = window.open('about:blank')</script>", baseURL: nil)
        try await waitUntil { login.popups.count == 1 }
        page.evaluateJavaScript("p.close()", completionHandler: nil)
        try await waitUntil { login.popups.isEmpty }
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<150 where !condition() { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(condition())
    }
}
