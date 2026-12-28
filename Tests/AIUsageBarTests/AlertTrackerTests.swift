import XCTest
@testable import AIUsageBar

final class AlertTrackerTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_900_000_000)

    private func snapshot(_ percent: Double, resetsIn seconds: TimeInterval = 3600, at date: Date) -> ProviderSnapshot {
        ProviderSnapshot(provider: .claude, windows: [
            UsageWindow(label: "5-hour", usedPercent: percent, resetsAt: date.addingTimeInterval(seconds)),
        ])
    }

    func testAlertsOncePerThreshold() {
        var tracker = AlertTracker()
        XCTAssertEqual(tracker.newAlerts(for: snapshot(79.9, at: now), now: now), [])
        XCTAssertEqual(tracker.newAlerts(for: snapshot(82, at: now), now: now).map(\.title), ["Claude: 82% used"])
        XCTAssertEqual(tracker.newAlerts(for: snapshot(85, at: now), now: now), [])
        XCTAssertEqual(tracker.newAlerts(for: snapshot(91, at: now), now: now).count, 1)
        XCTAssertEqual(tracker.newAlerts(for: snapshot(100, at: now), now: now), [])
    }

    func testJumpPastBothThresholdsAlertsOnce() {
        var tracker = AlertTracker()
        XCTAssertEqual(tracker.newAlerts(for: snapshot(95, at: now), now: now).count, 1)
        XCTAssertEqual(tracker.newAlerts(for: snapshot(95, at: now), now: now), [])
    }

    func testHoveringDoesNotRepeat() {
        var tracker = AlertTracker()
        _ = tracker.newAlerts(for: snapshot(80, at: now), now: now)
        XCTAssertEqual(tracker.newAlerts(for: snapshot(79, at: now), now: now), [])
        XCTAssertEqual(tracker.newAlerts(for: snapshot(80, at: now), now: now), [])
    }

    func testAlertsAgainAfterReset() {
        var tracker = AlertTracker()
        _ = tracker.newAlerts(for: snapshot(85, at: now), now: now)
        let later = now.addingTimeInterval(3601)
        XCTAssertEqual(tracker.newAlerts(for: snapshot(85, at: later), now: later).count, 1)
    }

    func testIgnoresAWindowThatHasAlreadyReset() {
        var tracker = AlertTracker()
        XCTAssertEqual(tracker.newAlerts(for: snapshot(95, resetsIn: -1, at: now), now: now), [])
    }

    func testRemembersAcrossRestart() throws {
        var tracker = AlertTracker()
        _ = tracker.newAlerts(for: snapshot(85, at: now), now: now)
        var restored = try JSONDecoder().decode(AlertTracker.self, from: JSONEncoder().encode(tracker))
        XCTAssertEqual(restored.newAlerts(for: snapshot(85, at: now), now: now), [])
    }
}
