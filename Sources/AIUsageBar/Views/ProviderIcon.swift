import AppKit
import SwiftUI

/// Optional custom icons supplied by the user.
/// Put claude / codex / antigravity / grok .pdf or .png files in
/// ~/Library/Application Support/AIUsageBar/Icons. Monochrome images with a
/// transparent background work best; they're tinted to match the menu bar.
@MainActor
enum ProviderIcons {
    static let folder: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/AIUsageBar/Icons", isDirectory: true)

    private static var cache: [ProviderID: NSImage?] = [:]

    static func image(for provider: ProviderID) -> NSImage? {
        if let cached = cache[provider] { return cached }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        var found: NSImage?
        for ext in ["pdf", "png", "svg"] {
            let url = folder.appendingPathComponent("\(provider.rawValue).\(ext)")
            if let image = NSImage(contentsOf: url) {
                image.isTemplate = true
                found = image
                break
            }
        }
        cache[provider] = found
        return found
    }

    static func reload() {
        cache.removeAll()
    }
}

/// The user's icon for a provider if there is one, otherwise an SF Symbol.
struct ProviderIcon: View {
    let provider: ProviderID
    var size: CGFloat = 14

    var body: some View {
        if let image = ProviderIcons.image(for: provider) {
            Image(nsImage: image)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
        } else {
            Image(systemName: provider.symbol)
                .font(.system(size: size * 0.9))
                .frame(width: size, height: size)
        }
    }
}

/// Menu bar items can't lay out several images and texts directly,
/// so the whole row is drawn into one template image.
struct MenuBarLabel: View {
    let store: UsageStore

    var body: some View {
        Image(nsImage: rendered)
    }

    private var rendered: NSImage {
        let items = store.menuBarItems
        let content = HStack(spacing: 9) {
            if items.isEmpty {
                Text("AI")
            }
            ForEach(items) { item in
                HStack(spacing: 3) {
                    ProviderIcon(provider: item.provider, size: 13)
                    Text(item.text)
                        .monospacedDigit()
                }
                .opacity(item.dimmed ? 0.45 : 1)
            }
        }
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(.black)
        .padding(.horizontal, 1)

        let renderer = ImageRenderer(content: content)
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        let image = renderer.nsImage ?? NSImage()
        image.isTemplate = true
        return image
    }
}
