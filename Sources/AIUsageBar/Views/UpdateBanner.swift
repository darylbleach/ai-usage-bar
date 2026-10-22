import SwiftUI

struct UpdateBanner: View {
    let updater: Updater

    var body: some View {
        switch updater.state {
        case .idle:
            EmptyView()
        case .available:
            banner {
                Label("Update downloaded", systemImage: "arrow.down.circle")
                Spacer()
                Button("Install") { updater.install() }
                    .controlSize(.small)
            }
        case .building:
            banner {
                ProgressView().controlSize(.small)
                Text("Building update. The app will restart")
                Spacer()
            }
        case .failed(let message):
            banner {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                Spacer()
                Button("Retry") { updater.retry() }
                    .controlSize(.small)
            }
        }
    }

    private func banner<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8) { content() }
            .font(.caption)
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 8).fill(.blue.opacity(0.15)))
    }
}
