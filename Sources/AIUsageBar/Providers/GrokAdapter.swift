import Foundation

enum GrokConfig {
    static let endpointKey = "grok.usageEndpoint"

    static let defaultEndpoint = "https://grok.com/dashboard/api/dashboard/v2/usage-status?scope=user"

    /// Uses the Settings value if set, otherwise the known usage-status endpoint.
    static var endpoint: URL? {
        let custom = UserDefaults.standard.string(forKey: endpointKey) ?? ""
        return URL(string: custom.isEmpty ? defaultEndpoint : custom)
    }
}

/// Tracks Grok's single weekly pool (shared across grok.com, X and the apps).
struct GrokAdapter: UsageAdapter {
    let provider: ProviderID = .grok

    func fetch() async throws -> ProviderSnapshot {
        let session = await MainActor.run { WebSession.grok }
        await session.restoreSavedCookiesIfNeeded()
        guard !(await session.cookies()).isEmpty else {
            throw AdapterError.needsLogin("Sign in to grok.com")
        }
        guard let endpoint = GrokConfig.endpoint else {
            throw AdapterError.notConfigured("Add the usage endpoint in Settings")
        }

        let (status, body) = try await session.fetchInPage(endpoint)
        switch status {
        case 200..<300:
            break
        case 401:
            throw AdapterError.needsLogin("Grok session expired. Sign in again")
        default:
            throw AdapterError.badResponse("Grok returned HTTP \(status). Try signing in again")
        }

        let usage: GrokUsageStatus
        do {
            usage = try JSONDecoder().decode(GrokUsageStatus.self, from: Data(body.utf8))
        } catch {
            throw AdapterError.badResponse("Grok usage format changed")
        }
        let snapshot = try Self.snapshot(from: usage)
        await session.saveCookies()
        return snapshot
    }

    static func snapshot(from status: GrokUsageStatus) throws -> ProviderSnapshot {
        guard let weekly = status.weeklyIncludedUsage,
              let budget = weekly.budgetCents, budget > 0 else {
            throw AdapterError.badResponse("No weekly budget in Grok response")
        }

        let window = UsageWindow(
            label: "Weekly",
            usedPercent: weekly.usedCents / budget * 100,
            resetsAt: JSONValue.date(weekly.resetsAt)
        )

        var notes = ["Weekly pool shared across Grok apps"]
        if let extra = status.monthlyUsage?.usedCents, extra > 0 {
            notes.append(String(format: "Extra usage this month: $%.2f", extra / 100))
        }
        if let availability = status.availability, availability != "available" {
            notes.append("Grok reports: \(availability)")
        }

        return ProviderSnapshot(
            provider: .grok,
            windows: [window],
            note: notes.joined(separator: "\n"),
            updatedAt: Date()
        )
    }
}

/// Response of grok.com/dashboard/api/dashboard/v2/usage-status?scope=user.
/// Amounts are in cents; the weekly limit is a spend budget, not a message count.
struct GrokUsageStatus: Decodable {
    let availability: String?
    let monthlyUsage: Monthly?
    let weeklyIncludedUsage: Weekly?

    struct Weekly: Decodable {
        let usedCents: Double
        let budgetCents: Double?
        let periodStart: String?
        let resetsAt: String?
    }

    struct Monthly: Decodable {
        let usedCents: Double?
        let limitCents: Double?
        let resetsAt: String?
    }
}
