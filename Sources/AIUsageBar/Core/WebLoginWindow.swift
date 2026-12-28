import AppKit
import WebKit

/// A window showing the site, with a line of help and progress underneath. Sign in
/// normally; it closes itself once usage can be read, then the card refreshes.
@MainActor
final class WebLoginWindow: NSObject, NSWindowDelegate, WKUIDelegate {
    static let grok = WebLoginWindow(
        session: .grok, provider: .grok,
        hint: "Click Sign in on the page. If Google or X refuses to open here, use email."
    )
    static let claude = WebLoginWindow(
        session: .claude, provider: .claude,
        hint: "Easiest: continue with email, copy the link claude.ai sends you, then click Paste Email Link. "
            + "Google may refuse to sign in here.",
        emailLinkDomains: ["claude.ai", "claude.com"]
    )

    static func forProvider(_ provider: ProviderID) -> WebLoginWindow? {
        switch provider {
        case .grok: return grok
        case .claude: return claude
        default: return nil
        }
    }

    let provider: ProviderID
    var onClose: (() -> Void)?
    private let session: WebSession
    private let hint: String
    private let emailLinkDomains: [String]
    private var window: NSWindow?
    private var webView: WKWebView?
    private(set) var popups: [NSWindow] = []
    private let status = NSTextField(wrappingLabelWithString: "")
    private var checkTask: Task<Void, Never>?

    private init(session: WebSession, provider: ProviderID, hint: String, emailLinkDomains: [String] = []) {
        self.session = session
        self.provider = provider
        self.hint = hint
        self.emailLinkDomains = emailLinkDomains
    }

    func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webView = makeWebView(config)
        webView.load(URLRequest(url: session.loginURL))
        self.webView = webView

        let w = makeWindow(title: "Sign in to \(session.name)", size: NSSize(width: 960, height: 760))
        w.contentView = layout(webView)
        w.center()
        window = w

        status.stringValue = hint
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        startWatchingForSignIn()
    }

    private func makeWebView(_ config: WKWebViewConfiguration) -> WKWebView {
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = WebSession.userAgent
        webView.uiDelegate = self
        return webView
    }

    private func makeWindow(title: String, size: NSSize) -> NSWindow {
        let w = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        w.title = title
        w.isReleasedWhenClosed = false
        w.delegate = self
        return w
    }

    private func layout(_ webView: WKWebView) -> NSView {
        status.textColor = .secondaryLabelColor
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let bar = NSStackView(views: [status])
        bar.spacing = 12
        bar.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        if !emailLinkDomains.isEmpty {
            let button = NSButton(title: "Paste Email Link", target: self, action: #selector(pasteEmailLink))
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            bar.addArrangedSubview(button)
        }

        let content = NSView()
        for view in [webView, bar] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            ])
        }
        bar.setContentHuggingPriority(.required, for: .vertical)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: content.topAnchor),
            webView.bottomAnchor.constraint(equalTo: bar.topAnchor),
            bar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        return content
    }

    // MARK: - Email links

    /// Clicking the emailed link opens your browser and signs in there instead of here.
    @objc private func pasteEmailLink() {
        let copied = NSPasteboard.general.string(forType: .string) ?? ""
        guard let url = Self.emailLink(from: copied, domains: emailLinkDomains) else {
            status.stringValue = "The clipboard doesn't hold a claude.ai link. In the email, right-click the "
                + "sign-in button and copy its link, then try again."
            return
        }
        webView?.load(URLRequest(url: url))
    }

    nonisolated static func emailLink(from text: String, domains: [String]) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "https", let host = url.host,
              domains.contains(where: { WebSession.host(host, isIn: $0) }) else { return nil }
        return url
    }

    // MARK: - Watching for the sign-in

    private func checkUsage() async throws {
        switch provider {
        case .grok: _ = try await GrokAdapter().fetch()
        case .claude: _ = try await ClaudeAdapter().fetchFromWeb()
        default: break
        }
    }

    /// Sites sign in without a full page load, so poll until usage can be read.
    private func startWatchingForSignIn() {
        checkTask?.cancel()
        checkTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self, !Task.isCancelled else { return }
                do {
                    try await self.checkUsage()
                    guard !Task.isCancelled else { return }
                    self.window?.close()
                    return
                } catch AdapterError.needsLogin {
                    // Still signing in.
                } catch {
                    // Without this the window would just sit there, looking like the sign-in failed.
                    if self.session.connection == .signedIn {
                        self.status.stringValue = "You're signed in, but usage couldn't be read: "
                            + "\(error.localizedDescription). You can close this window."
                    }
                }
            }
        }
    }

    // MARK: - Pop-ups

    /// "Continue with Google", Apple and X open a pop-up, which WebKit drops unless it's given a window.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let popup = makeWebView(configuration)
        let size = NSSize(
            width: max(windowFeatures.width?.doubleValue ?? 0, 520),
            height: max(windowFeatures.height?.doubleValue ?? 0, 640)
        )
        let w = makeWindow(title: "Sign in to \(session.name)", size: size)
        w.contentView = popup
        w.center()
        popups.append(w)
        w.makeKeyAndOrderFront(nil)
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        popups.first { $0.contentView === webView }?.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }
        guard closing === window else {
            popups.removeAll { $0 === closing }
            return
        }
        checkTask?.cancel()
        checkTask = nil
        window = nil
        webView = nil
        popups.forEach { $0.close() }
        onClose?()
    }
}
