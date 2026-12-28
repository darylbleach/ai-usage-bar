import AppKit
import Foundation
import Observation
import WebKit

/// A signed-in website session (grok.com, claude.ai) used to read usage the way
/// the site itself does: requests run inside a hidden page of that site, and
/// cookies are saved to a private file so restarts and updates keep the login.
@MainActor
@Observable
final class WebSession {
    /// What the site said the last time we asked. A network failure doesn't change it.
    enum Connection { case unknown, signedOut, expired, signedIn }

    nonisolated static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    static let grok = WebSession(
        name: "Grok",
        domain: "grok.com",
        // Grok signs in through these, and they'd sign you straight back in to the same account.
        signInDomains: ["x.ai", "spacexsi.com"],
        loginURL: URL(string: "https://grok.com")!,
        pageURL: URL(string: "https://grok.com/dashboard")!,
        fileName: "grok-session.plist",
        legacyKeychain: (service: "AIUsageBar Grok session", account: "grok.com cookies")
    )

    static let claude = WebSession(
        name: "Claude",
        domain: "claude.ai",
        signInDomains: [],
        loginURL: URL(string: "https://claude.ai/login")!,
        pageURL: URL(string: "https://claude.ai/settings/usage")!,
        fileName: "claude-session.plist",
        legacyKeychain: nil
    )

    let name: String
    let domain: String
    let loginURL: URL
    let pageURL: URL
    private(set) var connection: Connection = .unknown
    private let signInDomains: [String]
    private let sessionFile: URL
    private let legacyKeychain: (service: String, account: String)?
    @ObservationIgnored private var page: WKWebView?
    @ObservationIgnored private var pageLoadedAt = Date.distantPast
    @ObservationIgnored private var restored = false

    private init(
        name: String,
        domain: String,
        signInDomains: [String],
        loginURL: URL,
        pageURL: URL,
        fileName: String,
        legacyKeychain: (service: String, account: String)?
    ) {
        self.name = name
        self.domain = domain
        self.signInDomains = signInDomains
        self.loginURL = loginURL
        self.pageURL = pageURL
        self.legacyKeychain = legacyKeychain
        self.sessionFile = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AIUsageBar/\(fileName)")
    }

    // MARK: - Cookies

    func cookies() async -> [HTTPCookie] {
        await cookies(in: [domain])
    }

    private func cookies(in domains: [String]) async -> [HTTPCookie] {
        let all = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        return all.filter { cookie in domains.contains { Self.host(cookie.domain, isIn: $0) } }
    }

    /// "claude.ai", ".claude.ai" and "www.claude.ai" are in "claude.ai"; "notclaude.ai" isn't.
    nonisolated static func host(_ host: String, isIn domain: String) -> Bool {
        host == domain || host.hasSuffix(".\(domain)")
    }

    func signOut() async {
        let store = WKWebsiteDataStore.default().httpCookieStore
        for cookie in await cookies(in: [domain] + signInDomains) {
            await store.deleteCookie(cookie)
        }
        try? FileManager.default.removeItem(at: sessionFile)
        restored = true
        page = nil
        connection = .signedOut
    }

    /// Adds a cookie copied from your browser, for accounts that can't sign in
    /// inside the app (e.g. Google sign-in, which blocks embedded windows).
    /// Returns the cookies it replaced, so a value that doesn't work can be undone with
    /// `putBack`. Nothing is saved to disk until the site accepts it.
    func importCookie(name: String, value: String) async -> [HTTPCookie] {
        let previous = await removeCookies(named: name)
        let properties: [HTTPCookiePropertyKey: Any] = [
            .name: name,
            .value: value,
            .domain: ".\(domain)",
            .path: "/",
            .secure: "TRUE",
            .expires: Date().addingTimeInterval(30 * 86_400),
        ]
        if let cookie = HTTPCookie(properties: properties) {
            await WKWebsiteDataStore.default().httpCookieStore.setCookie(cookie)
        }
        page = nil
        return previous
    }

    func putBack(_ previous: [HTTPCookie], name: String) async {
        await removeCookies(named: name)
        for cookie in previous {
            await WKWebsiteDataStore.default().httpCookieStore.setCookie(cookie)
        }
        page = nil
    }

    @discardableResult
    private func removeCookies(named name: String) async -> [HTTPCookie] {
        let matching = (await cookies()).filter { $0.name == name }
        for cookie in matching {
            await WKWebsiteDataStore.default().httpCookieStore.deleteCookie(cookie)
        }
        return matching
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

    /// Once per launch: put back saved cookies that WebKit no longer has. WebKit drops
    /// session cookies on quit but keeps others, so "has some cookies" doesn't mean signed in.
    func restoreSavedCookiesIfNeeded() async {
        guard !restored else { return }
        restored = true

        var saved = try? Data(contentsOf: sessionFile)
        // Tried once ever: macOS may show a password dialog for this item, and it shouldn't come back.
        let triedKeychainKey = "\(domain).triedLegacyKeychain"
        if saved == nil, let legacy = legacyKeychain, !UserDefaults.standard.bool(forKey: triedKeychainKey) {
            UserDefaults.standard.set(true, forKey: triedKeychainKey)
            if let old = Keychain.genericPasswordWithoutPrompt(service: legacy.service, account: legacy.account) {
                saved = old
                writePrivately(old)
                Keychain.deleteGenericPassword(service: legacy.service, account: legacy.account)
            }
        }

        guard let data = saved,
              let list = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [[String: Any]]
        else { return }

        let cookies = list.compactMap { dict in
            HTTPCookie(properties: Dictionary(
                uniqueKeysWithValues: dict.map { (HTTPCookiePropertyKey($0.key), $0.value) }))
        }
        let store = WKWebsiteDataStore.default().httpCookieStore
        for cookie in Self.cookiesToRestore(saved: cookies, current: await self.cookies()) {
            await store.setCookie(cookie)
        }
    }

    /// Saved cookies that haven't expired and that WebKit doesn't already have a newer copy of.
    nonisolated static func cookiesToRestore(
        saved: [HTTPCookie], current: [HTTPCookie], now: Date = Date()
    ) -> [HTTPCookie] {
        saved.filter { cookie in
            if let expiry = cookie.expiresDate, expiry < now { return false }
            return !current.contains {
                $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path
            }
        }
    }

    private func writePrivately(_ data: Data) {
        let fm = FileManager.default
        try? fm.createDirectory(at: sessionFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? data.write(to: sessionFile, options: .atomic)) != nil else { return }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sessionFile.path)
    }

    // MARK: - Requests

    private func signInError() -> AdapterError {
        // A session is only saved once it has worked, so a saved one that's refused has expired.
        let expired = FileManager.default.fileExists(atPath: sessionFile.path)
        connection = expired ? .expired : .signedOut
        return .needsLogin(expired ? "Your \(domain) sign-in has expired" : "Sign in to \(domain)")
    }

    /// Restores the saved session, and fails if there's nothing to sign in with.
    func prepare() async throws {
        await restoreSavedCookiesIfNeeded()
        if (await cookies()).isEmpty { throw signInError() }
    }

    /// Reads `url` as the signed-in user, noting whether the site still accepts the session.
    func read(_ url: URL) async throws -> Data {
        let (status, body) = try await fetchInPage(url)
        switch status {
        case 200..<300:
            connection = .signedIn
            return Data(body.utf8)
        case 401, 403:
            throw signInError()
        default:
            throw AdapterError.badResponse("\(domain) returned HTTP \(status)")
        }
    }

    /// Runs `fetch(url)` from inside a loaded page of this site and returns status + body.
    /// A page that crashed or navigated away since last time is reloaded and tried once more.
    func fetchInPage(_ url: URL) async throws -> (status: Int, body: String) {
        do {
            return try await fetchOnce(url)
        } catch is PageLost {
            do { return try await fetchOnce(url) } catch is PageLost {
                throw AdapterError.badResponse("Couldn't reach \(domain). Retrying shortly")
            }
        }
    }

    private struct PageLost: Error {}

    private func fetchOnce(_ url: URL) async throws -> (status: Int, body: String) {
        let web = try await loadedPage()
        let script = """
        const r = await fetch(url, {
            credentials: 'include',
            headers: { 'Accept': 'application/json' },
            signal: AbortSignal.timeout(20000),
        });
        const challenged = r.headers.get('cf-mitigated') === 'challenge';
        return { status: r.status, body: await r.text(), challenged };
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
            if dict["challenged"] as? Bool == true {
                // A bot check, not a sign-out. Loading the page afresh usually clears it.
                if Date().timeIntervalSince(pageLoadedAt) > 60 { page = nil }
                throw AdapterError.badResponse("\(domain) is checking your browser. Retrying shortly")
            }
            return (Int(status), body)
        } catch let error as AdapterError {
            throw error
        } catch {
            page = nil
            throw PageLost()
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
        pageLoadedAt = Date()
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
