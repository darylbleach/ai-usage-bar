import Foundation

enum ProviderID: String, CaseIterable, Identifiable {
    case claude, codex, antigravity, grok

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        case .grok: return "Grok"
        }
    }

    /// SF Symbol shown in each card header.
    var symbol: String {
        switch self {
        case .claude: return "asterisk"
        case .codex: return "terminal"
        case .antigravity: return "sparkles"
        case .grok: return "bolt"
        }
    }

    /// Short tag used in the menu bar summary.
    var tag: String {
        switch self {
        case .claude: return "Cl"
        case .codex: return "Cx"
        case .antigravity: return "Ag"
        case .grok: return "Gk"
        }
    }
}

/// One provider in the menu bar: "23", "81ʷ", "92!" (90 %+), or "—" when every
/// limit has reset since the last reading. Dimmed when the reading is over 45 minutes old.
struct MenuBarItem: Identifiable {
    let provider: ProviderID
    let text: String
    let dimmed: Bool
    var id: ProviderID { provider }
}

extension UsageWindow {
    /// The window has rolled over since this reading was taken.
    var hasReset: Bool { resetsAt.map { $0 <= Date() } ?? false }
}

/// One rolling limit, e.g. "5-hour" or "Weekly".
struct UsageWindow: Identifiable, Hashable {
    var id: String { label }
    var label: String
    var usedPercent: Double      // 0...100
    var resetsAt: Date?
}

enum ProviderStatus: Equatable {
    case loading
    case ok
    case needsLogin(String)
    case notConfigured(String)
    case failed(String)
}

struct ProviderSnapshot {
    var provider: ProviderID
    var planName: String? = nil
    var windows: [UsageWindow] = []
    var note: String? = nil
    /// Set when these numbers are fine but signing in again would give better ones.
    var signInHint: String? = nil
    var status: ProviderStatus = .ok
    var updatedAt: Date? = nil

    var isFailure: Bool {
        if case .failed = status { return true }
        return false
    }

    var needsSignIn: Bool {
        if case .needsLogin = status { return true }
        return signInHint != nil
    }

    /// The most-used window, which is the one that will block you first.
    var peakPercent: Double? { windows.map(\.usedPercent).max() }

    static func loading(_ provider: ProviderID) -> ProviderSnapshot {
        ProviderSnapshot(provider: provider, status: .loading)
    }
}

enum AdapterError: LocalizedError {
    case needsLogin(String)
    case notConfigured(String)
    case badResponse(String)

    var errorDescription: String? {
        switch self {
        case .needsLogin(let m), .notConfigured(let m), .badResponse(let m): return m
        }
    }
}

/// Each provider implements this. Add a provider = add an adapter.
protocol UsageAdapter: Sendable {
    var provider: ProviderID { get }
    func fetch() async throws -> ProviderSnapshot
}
