import SwiftUI

struct ProviderCard: View {
    let snapshot: ProviderSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                ProviderIcon(provider: snapshot.provider, size: 15)
                    .frame(width: 18)
                Text(snapshot.provider.displayName)
                    .font(.system(size: 13, weight: .semibold))
                if let plan = snapshot.planName {
                    Text(plan)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let updated = snapshot.updatedAt {
                    RelativeTimeText(date: updated)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            ForEach(snapshot.windows) { UsageRow(window: $0) }

            statusLine

            if snapshot.status == .ok, let note = snapshot.note {
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.5)))
    }

    @ViewBuilder
    private var statusLine: some View {
        switch snapshot.status {
        case .ok:
            if let hint = snapshot.signInHint { signInRow(hint) }
        case .loading:
            Text("Loading…")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .notConfigured(let message):
            Label(message, systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
                .lineLimit(2)
        case .needsLogin(let message):
            signInRow(message)
        }
    }

    private func signInRow(_ message: String) -> some View {
        HStack {
            Label(message, systemImage: "person.crop.circle.badge.exclamationmark")
                .font(.caption)
            Spacer()
            if let login = WebLoginWindow.forProvider(snapshot.provider) {
                Button("Sign in") { login.show() }
                    .controlSize(.small)
            } else if snapshot.provider == .codex {
                Button("Sign in") { CodexSignIn.start() }
                    .controlSize(.small)
                    .help("Runs codex login in Terminal")
            }
        }
    }
}

struct UsageRow: View {
    let window: UsageWindow

    var body: some View {
        HStack(spacing: 8) {
            Text(window.label)
                .font(.caption)
                .lineLimit(1)
                .frame(width: 118, alignment: .leading)
                .help(window.label)
            UsageBar(fraction: window.hasReset ? 0 : window.usedPercent / 100)
                .frame(height: 5)
            Text(window.hasReset ? "—" : "\(Int(window.usedPercent.rounded()))%")
                .font(.caption.monospacedDigit().weight(.semibold))
                .frame(width: 36, alignment: .trailing)
            Text(window.hasReset ? "has reset" : window.resetsAt.map { "resets \(ResetFormat.string($0))" } ?? "")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 96, alignment: .leading)
        }
    }
}

struct UsageBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(color)
                    .frame(width: max(4, geo.size.width * min(max(fraction, 0), 1)))
            }
        }
    }

    private var color: Color {
        if fraction < 0.5 { return .accentColor }
        if fraction < 0.8 { return .orange }
        return .red
    }
}

enum ResetFormat {
    static func string(_ date: Date) -> String {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate(Calendar.current.isDateInToday(date) ? "jmm" : "EEEjmm")
        return f.string(from: date)
    }
}

struct RelativeTimeText: View {
    let date: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            Text("updated \(Self.short(context.date.timeIntervalSince(date)))")
        }
    }

    static func short(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m ago" }
        if seconds < 86_400 { return "\(Int(seconds / 3600))h ago" }
        return "\(Int(seconds / 86_400))d ago"
    }
}
