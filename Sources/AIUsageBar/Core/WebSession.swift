import AppKit
import Foundation
import WebKit

/// A signed-in website session (grok.com, claude.ai) used to read usage the way
/// the site itself does: requests run inside a hidden page of that site, and
/// cookies are saved to a private file so restarts and updates keep the login.
@MainActor
final class WebSession {
    nonisolated static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    static let grok = WebSession(
        name: "Grok",
        domain: "grok.com",
        loginURL: URL(string: "https://grok.com")!,
        pageURL: URL(string: "https://grok.com/dashboard")!,
        fileName: "grok-session.plist",
        legacyKeychain: (service: "AIUsageBar Grok session", account: "grok.com cookies")
    )

    static let claude = WebSession(
        name: "Claude",
        domain: "claude.ai",
        loginURL: URL(string: "https://claude.ai/login")!,
        pageURL: URL(string: "https://claude.ai/settings/usage")!,
        fileName: "claude-session.plist",
        legacyKeychain: nil
    )

    let name: String
    let domain: String
    let loginURL: URL
    let pageURL: URL
    private let sessionFile: URL
    private let legacyKeychain: (service: String, account: String)?
    private var page: WKWebView?
    private var restored = false

    private init(
        name: String,
        domain: String,
        loginURL: URL,
        pageURL: URL,
        fileName: String,
        legacyKeychain: (service: String, account: String)?
    ) {
        self.name = name
        self.domain = domain
        self.loginURL = loginURL
        self.pageURL = pageURL
        self.legacyKeychain = legacyKeychain
        self.sessionFile = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AIUsageBar/\(fileName)")
    }

    // MARK: - Cookies

    func cookies() async -> [HTTPCookie] {
        let all = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        return all.filter { $0.domain.hasSuffix(domain) }
    }

    func signOut() async {
        let store = WKWebsiteDataStore.default().httpCookieStore
        for cookie in await cookies() {
            await store.deleteCookie(cookie)
        }
        try? FileManager.default.removeItem(at: sessionFile)
        restored = true
        page = nil
    }

    /// Adds a cookie copied from your browser, for accounts that can't sign in
    /// inside the app (e.g. Google sign-in, which blocks embedded windows).
    func importCookie(name: String, value: String) async {
        let properties: [HTTPCookiePropertyKey: Any] = [
            .name: name,
            .value: value,
            .domain: ".\(domain)",
            .path: "/",
            .secure: "TRUE",
            .expires: Date().addingTimeInterval(30 * 86_400),
        ]
        guard let cookie = HTTPCookie(properties: properties) else { return }
        await WKWebsiteDataStore.default().httpCookieStore.setCookie(cookie)
        restored = true
        page = nil
        await saveCookies()
    }

    /// Saves cookies (including session cookies WebKit drops on quit) to a
    /// private file, permissions 600.
    func saveCookies() async {
        let list: [[String: Any]] = (await cookies()).compactMap { cookie in
            guard let properties = cookie.properties else { return nil }
            var out: [String: Any] = [:]
            for (key, value) in properties {
                switch value {
                case let string as String: out[key.rawValue] = string
                case let date as Date: out[key.rawValue] = date
                case let number as NSNumber: out[key.rawValue] = number
                case let url as URL: out[key.rawValue] = url.absoluteString
                default: break
                }
            }
            return out
        }
        guard !list.isEmpty,
              let data = try? PropertyListSerialization.data(fromPropertyList: list, format: .binary, options: 0)
        else { return }
        writePrivately(data)
    }

    /// Once per launch: if WebKit has no cookies for this site, put the saved ones back.
    func restoreSavedCookiesIfNeeded() async {
        guard !restored else { return }
        restored = true
        guard (await cookies()).isEmpty else { return }

        var saved = try? Data(contentsOf: sessionFile)
        if saved == nil, let legacy = legacyKeychain,
           let old = Keychain.genericPasswordWithoutPrompt(service: legacy.service, account: legacy.account) {
            saved = old
            writePrivately(old)
            Keychain.deleteGenericPassword(service: legacy.service, account: legacy.account)
        }

        guard let data = saved,
              let list = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [[String: Any]]
        else { return }

        let store = WKWebsiteDataStore.default().httpCookieStore
        for dict in list {
            let properties = Dictionary(uniqueKeysWithValues: dict.map { (HTTPCookiePropertyKey($0.key), $0.value) })
            guard let cookie = HTTPCookie(properties: properties) else { continue }
            if let expiry = cookie.expiresDate, expiry < Date() { continue }
            await store.setCookie(cookie)
        }
    }

    private func writePrivately(_ data: Data) {
        let fm = FileManager.default
        try? fm.createDirectory(at: sessionFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? data.write(to: sessionFile, options: .atomic)) != nil else { return }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sessionFile.path)
    }

    // MARK: - Requests

    /// Runs `fetch(url)` from inside a loaded page of this site and returns status + body.
    func fetchInPage(_ url: URL) async throws -> (status: Int, body: String) {
        let web = try await loadedPage()
        let script = """
        const r = await fetch(url, { credentials: 'include', headers: { 'Accept': 'application/json' } });
        return { status: r.status, body: await r.text() };
        """
        do {
            let result = try await web.callAsyncJavaScript(
                script,
                arguments: ["url": url.absoluteString],
                contentWorld: .page
            )
            guard let dict = result as? [String: Any],
                  let status = JSONValue.double(dict["status"]),
                  let body = dict["body"] as? String else {
                throw AdapterError.badResponse("Unexpected result from \(domain)")
            }
            return (Int(status), body)
        } catch let error as AdapterError {
            throw error
        } catch {
            // The page may have navigated away (e.g. a challenge); reload next time.
            page = nil
            throw AdapterError.badResponse("Couldn't reach \(domain). Retrying shortly")
        }
    }

    private func loadedPage() async throws -> WKWebView {
        if let page, page.url?.host?.hasSuffix(domain) == true, !page.isLoading {
            return page
        }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        web.customUserAgent = Self.userAgent

        let loader = PageLoader()
        web.navigationDelegate = loader
        web.load(URLRequest(url: pageURL))
        try await loader.wait(timeout: .seconds(20), site: domain)
        web.navigationDelegate = nil

        page = web
        return web
    }
}

/// Waits for a WKWebView's first page load to finish.
@MainActor
private final class PageLoader: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?

    func wait(timeout: Duration, site: String) async throws {
        Task { [weak self] in
            try? await Task.sleep(for: timeout)
            self?.finish(AdapterError.badResponse("\(site) took too long to load"))
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            continuation = c
        }
    }

    private func finish(_ error: Error?) {
        guard let c = continuation else { return }
        continuation = nil
        if let error { c.resume(throwing: error) } else { c.resume() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finish(nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(error)
    }
}

/// A plain window showing the site. Sign in normally; it closes itself once
/// usage can be read, then the menu refreshes.
@MainActor
final class WebLoginWindow: NSObject, NSWindowDelegate {
    static let grok = WebLoginWindow(session: .grok, provider: .grok)
    static let claude = WebLoginWindow(session: .claude, provider: .claude)

    static func forProvider(_ provider: ProviderID) -> WebLoginWindow? {
        switch provider {
        case .grok: return grok
        case .claude: return claude
        default: return nil
        }
    }

    var onClose: (() -> Void)?
    private let session: WebSession
    private let provider: ProviderID
    private var window: NSWindow?
    private var checkTask: Task<Void, Never>?

    private init(session: WebSession, provider: ProviderID) {
        self.session = session
        self.provider = provider
    }

    private func canReadUsage() async -> Bool {
        switch provider {
        case .grok: return (try? await GrokAdapter().fetch()) != nil
        case .claude: return (try? await ClaudeAdapter().fetchFromWeb()) != nil
        default: return false
        }
    }

    func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = WebSession.userAgent
        webView.load(URLRequest(url: session.loginURL))

        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 720),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        w.title = "Sign in to \(session.name)"
        w.contentView = webView
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.center()
        window = w

        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        startWatchingForSignIn()
    }

    /// Sites sign in without a full page load, so poll until usage can be read.
    private func startWatchingForSignIn() {
        checkTask?.cancel()
        checkTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self else { return }
                if await self.canReadUsage() {
                    self.window?.close()
                    return
                }
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        checkTask?.cancel()
        checkTask = nil
        window = nil
        onClose?()
    }
}
