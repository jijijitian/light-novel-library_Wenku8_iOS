import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Which mirror the app talks to.
///
/// The three names serve the same content, and `cc` and `com` answer every request with a 301
/// to `net` — see `redirectsToNet` — so the choice is about reachability rather than content:
/// a network that cannot resolve or reach one name can still reach another.
public enum SiteDomain: String, CaseIterable, Identifiable, Sendable {
    case net
    case cc
    case com

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .net: return "wenku8.net"
        case .cc: return "wenku8.cc"
        case .com: return "wenku8.com"
        }
    }

    /// Short form for a segmented control, where the full name does not fit.
    public var shortTitle: String {
        switch self {
        case .net: return ".net"
        case .cc: return ".cc"
        case .com: return ".com"
        }
    }

    public var host: String {
        switch self {
        case .net: return "https://www.wenku8.net"
        case .cc: return "https://www.wenku8.cc"
        case .com: return "https://www.wenku8.com"
        }
    }

    /// Whether this mirror is an alias that redirects to `net`.
    ///
    /// Measured: both `/` and `/wap/` answer 301 with `Location: https://www.wenku8.net/...`.
    /// It matters for two reasons — the request ends up on `net` anyway, and the session the
    /// site sets is therefore a `net` cookie, which is why switching mirrors does not sign the
    /// reader out.
    public var redirectsToNet: Bool { self != .net }

    /// Where the site is stored in preferences.
    public static let storageKey = "site.domain"

    /// The mirror the app is currently pointed at, for links that leave the app.
    ///
    /// Web sheets must follow it: a hard-coded host sent a reader who had chosen one mirror
    /// to the other.
    public static var current: SiteDomain {
        SiteDomain(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "")
            ?? .net
    }

    /// A link on the site, in this mirror.
    public func webURL(_ path: String) -> URL {
        URL(string: host + path) ?? URL(string: host)!
    }
}

public struct SiteEndpoints: Sendable {
    public var hosts: [String]
    public var wapHosts: [String]

    public init(
        hosts: [String] = ["https://www.wenku8.net", "https://www.wenku8.com"],
        wapHosts: [String] = ["https://www.wenku8.net/wap", "https://www.wenku8.com/wap"]
    ) {
        self.hosts = hosts
        self.wapHosts = wapHosts
    }

    /// The chosen mirror first, then the others as fallbacks.
    public init(domain: SiteDomain) {
        let order = [domain] + SiteDomain.allCases.filter { $0 != domain }
        self.hosts = order.map(\.host)
        self.wapHosts = order.map { "\($0.host)/wap" }
    }

    public static let `default` = SiteEndpoints()

    public var primaryHost: String { hosts.first ?? SiteDomain.net.host }
    public var primaryWAP: String { wapHosts.first ?? "\(SiteDomain.net.host)/wap" }
}

public final class Wenku8Client: @unchecked Sendable {
    public static let shared = Wenku8Client()

    /// The mobile WAP site and the desktop site answer to different clients: the
    /// desktop pages (book pages, yearly rankings) reject the Android Chrome agent
    /// with a Cloudflare challenge but serve an iPhone Safari agent normally.
    static let wapUserAgent =
        "Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) "
        + "Chrome/124.0.0.0 Mobile Safari/537.36"

    static let desktopUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 "
        + "(KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    let session: URLSession
    /// Dedicated session for large volume-pack downloads where the default 45s resource
    /// cap cuts slow or proxied `packtxt.php` transfers off midway even when the caller
    /// sets `request.timeoutInterval = 120`.
    let longTimeoutSession: URLSession
    let cookieStorage: HTTPCookieStorage
    private let endpointsLock = NSLock()
    private var _endpoints = SiteEndpoints.default
    public var endpoints: SiteEndpoints {
        get {
            endpointsLock.lock()
            defer { endpointsLock.unlock() }
            return _endpoints
        }
        set {
            endpointsLock.lock()
            _endpoints = newValue
            endpointsLock.unlock()
        }
    }

    /// Keeps the session's delegate alive; `URLSession` holds it weakly.
    private let redirectKeeper: RedirectKeeper

    /// Switches the mirror used for every desktop/WAP request.
    public func use(domain: SiteDomain) {
        endpoints = SiteEndpoints(domain: domain)
    }

    public init(configuration: URLSessionConfiguration? = nil) {
        let baseConfig = (configuration?.copy() as? URLSessionConfiguration) ?? .default
        baseConfig.timeoutIntervalForRequest = 20
        baseConfig.timeoutIntervalForResource = 45
        baseConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        baseConfig.httpCookieStorage = .shared
        baseConfig.httpShouldSetCookies = true
        baseConfig.httpCookieAcceptPolicy = .always
        baseConfig.httpAdditionalHeaders = ["Accept-Language": "zh-CN,zh;q=0.9"]

        let longConfig = (baseConfig.copy() as? URLSessionConfiguration) ?? .default
        longConfig.timeoutIntervalForRequest = 30
        longConfig.timeoutIntervalForResource = 180

        self.cookieStorage = .shared
        let delegate = RedirectKeeper()
        self.redirectKeeper = delegate
        self.session = URLSession(configuration: baseConfig, delegate: delegate, delegateQueue: nil)
        self.longTimeoutSession = URLSession(configuration: longConfig, delegate: delegate, delegateQueue: nil)
    }

    public struct Response: Sendable {
        public var data: Data
        public var status: Int
        public var finalURL: URL?

        public var text: String { TextDecoding.decode(data) }
    }

    /// Prints every request when `WENKU8_NET_LOG` is set, so a debug launch can show which
    /// host the app is actually talking to.
    private static func logRequest(_ request: URLRequest) {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["WENKU8_NET_LOG"] != nil else { return }
        let method = request.httpMethod ?? "GET"
        print("[net] \(method) \(request.url?.absoluteString ?? "-")")
        #endif
    }

    public func send(_ request: URLRequest) async throws -> Response {
        var request = request
        Self.logRequest(request)
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(Self.wapUserAgent, forHTTPHeaderField: "User-Agent")
        }
        if request.value(forHTTPHeaderField: "Accept-Language") == nil {
            request.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
        }
        do {
            let activeSession = request.timeoutInterval > 45 ? longTimeoutSession : session
            let (data, response) = try await activeSession.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw Wenku8Error.network("服务器没有返回有效响应")
            }
            if Self.isChallenge(data, response: http) {
                throw Wenku8Error.unavailable("文库对该页面启用了人机校验，请稍后再试")
            }
            if http.statusCode >= 400 {
                throw Wenku8Error.network("服务器返回状态码 \(http.statusCode)")
            }
            return Response(data: data, status: http.statusCode, finalURL: http.url)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as Wenku8Error {
            throw error
        } catch {
            throw Wenku8Error.network(Self.describe(error))
        }
    }

    /// Fetches an image, verifying HTTP 200 and image payload bytes so error HTML is never
    /// written into the offline image cache.
    public func imageData(_ url: URL, timeout: TimeInterval = 30) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              !data.isEmpty,
              !Self.isChallenge(data, response: http),
              Self.looksLikeImage(data, mimeType: http.mimeType) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw Wenku8Error.network("图片下载失败（状态码 \(code)）")
        }
        return data
    }

    static func looksLikeImage(_ data: Data, mimeType: String?) -> Bool {
        if let mime = mimeType?.lowercased(), mime.hasPrefix("text/") || mime.contains("html") {
            return false
        }
        let bytes = [UInt8](data.prefix(12))
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF { return true } // JPEG
        if bytes.count >= 8, bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47 { return true } // PNG
        if bytes.count >= 6, bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x38 { return true } // GIF
        if bytes.count >= 12,
           bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
           bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50 { return true } // WebP
        if bytes.count >= 2, bytes[0] == 0x42, bytes[1] == 0x4D { return true } // BMP
        if let mime = mimeType?.lowercased(), mime.hasPrefix("image/") { return true }
        return false
    }

    public func get(
        _ url: URL,
        referer: String? = nil,
        timeout: TimeInterval? = nil
    ) async throws -> Response {
        var request = URLRequest(url: url)
        if let timeout { request.timeoutInterval = timeout }
        request.setValue(
            "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            forHTTPHeaderField: "Accept"
        )
        if let referer {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        return try await send(request)
    }

    public func post(_ url: URL, fields: [String: String], referer: String? = nil) async throws -> Response {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        if let referer {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        let body = fields
            .sorted { $0.key < $1.key }
            .map { "\(TextDecoding.formEncode($0.key))=\(TextDecoding.formEncode($0.value))" }
            .joined(separator: "&")
        request.httpBody = Data(body.utf8)
        return try await send(request)
    }

    /// Fetches a WAP page, retrying the mirror host when the primary one fails.
    public func wap(_ path: String, referer: String? = nil) async throws -> String {
        try await withHostFallback(endpoints.wapHosts, path: path, referer: referer, desktop: false)
    }

    public func desktop(_ path: String, referer: String? = nil) async throws -> String {
        try await withHostFallback(endpoints.hosts, path: path, referer: referer, desktop: true)
    }

    /// POSTs an HTML form to the desktop site. Login and bookcase mutations live
    /// there: `login.php?do=submit` answers with an error page on bad credentials
    /// and a redirect on success, so the caller compares cookies afterwards.
    /// Fetches the login captcha image, plus the cookies that go with it.
    ///
    /// The captcha is bound to the session cookie it is issued with, so the same client must
    /// fetch the image and submit the answer — otherwise the code is checked against a
    /// different session and always fails.
    public func captchaImage() async throws -> Data {
        var lastError: Error?
        for host in endpoints.hosts {
            try Task.checkCancellation()
            guard let url = URL(string: host + "/checkcode.php") else { continue }
            do {
                var request = URLRequest(url: url)
                request.setValue(Self.desktopUserAgent, forHTTPHeaderField: "User-Agent")
                request.setValue("image/png,image/*;q=0.8", forHTTPHeaderField: "Accept")
                let response = try await send(request)
                guard response.status == 200, !response.data.isEmpty else {
                    throw Wenku8Error.unavailable("验证码图片为空")
                }
                return response.data
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        throw lastError ?? Wenku8Error.unavailable("无法获取验证码")
    }

    /// The origin that actually serves the chosen mirror.
    ///
    /// `cc` and `com` answer every request with a 301 to `net`, and following a 301 turns a
    /// POST into a GET — the body is dropped. A login form posted to an alias therefore
    /// arrived with no credentials, and the app reported 登录未生效. Asking where the page
    /// really lives first, and posting there, keeps the body.
    private func resolvedOrigin(wap: Bool) async -> String {
        let bases = wap ? endpoints.wapHosts : endpoints.hosts
        let suffix = wap ? "/" : "/login.php"
        for base in bases {
            guard let url = URL(string: base + suffix) else { continue }
            var request = URLRequest(url: url)
            // The agent matters: the site answers the same path differently for the mobile
            // and desktop clients, and resolving with the wrong one found no redirect at all.
            request.setValue(
                wap ? Self.wapUserAgent : Self.desktopUserAgent,
                forHTTPHeaderField: "User-Agent"
            )
            guard let response = try? await send(request) else { continue }
            if let final = response.finalURL, let scheme = final.scheme, let host = final.host {
                return "\(scheme)://\(host)"
            }
        }
        return endpoints.primaryHost
    }

    /// POSTs a WML form to the mobile site, trying each mirror in turn.
    public func wapPost(_ path: String, fields: [String: String]) async throws -> String {
        var lastError: Error?
        // The resolved origin comes first: posting to an alias loses the body to a 301.
        let origin = await resolvedOrigin(wap: true) + "/wap"
        let bases = [origin] + endpoints.wapHosts.filter { $0 != origin }
        for host in bases {
            try Task.checkCancellation()
            guard let url = URL(string: host + path) else { continue }
            do {
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                request.setValue(Self.wapUserAgent, forHTTPHeaderField: "User-Agent")
                let body = fields
                    .map { "\(TextDecoding.formEncode($0.key))=\(TextDecoding.formEncode($0.value))" }
                    .joined(separator: "&")
                request.httpBody = Data(body.utf8)
                let response = try await send(request)
                return TextDecoding.decode(response.data)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        throw lastError ?? Wenku8Error.unavailable("无法连接文库站点")
    }

    /// POSTs the desktop login form, which is guarded by an image captcha.
    ///
    /// Separate from `desktopPost` only in what it returns on failure: the caller needs the
    /// page to read the site's own message, not a thrown error.
    public func desktopLoginPost(
        username: String,
        password: String,
        captcha: String
    ) async throws -> String {
        var lastError: Error?
        // Same reason as `wapPost`: the alias would drop the body.
        let origin = await resolvedOrigin(wap: false)
        let bases = [origin] + endpoints.hosts.filter { $0 != origin }
        for host in bases {
            try Task.checkCancellation()
            guard let url = URL(string: host + "/login.php?do=submit") else { continue }
            do {
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                request.setValue(
                    "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                    forHTTPHeaderField: "Accept"
                )
                request.setValue(Self.desktopUserAgent, forHTTPHeaderField: "User-Agent")
                request.setValue(host + "/login.php", forHTTPHeaderField: "Referer")
                let fields = [
                    "action": "login",
                    "usecookie": "315360000",
                    "username": username,
                    "password": password,
                    "checkcode": captcha,
                ]
                request.httpBody = Data(fields
                    .sorted { $0.key < $1.key }
                    .map { "\(TextDecoding.formEncode($0.key))=\(TextDecoding.formEncode($0.value))" }
                    .joined(separator: "&").utf8)
                let response = try await send(request)
                return TextDecoding.decode(response.data)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        throw lastError ?? Wenku8Error.unavailable("无法连接文库站点")
    }

    public func desktopPost(_ path: String, fields: [String: String]) async throws -> String {
        var lastError: Error?
        for host in endpoints.hosts {
            try Task.checkCancellation()
            guard let url = URL(string: host + path) else { continue }
            do {
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                request.setValue(
                    "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                    forHTTPHeaderField: "Accept"
                )
                request.setValue(Self.desktopUserAgent, forHTTPHeaderField: "User-Agent")
                request.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
                let body = fields
                    .map { "\(TextDecoding.formEncode($0.key))=\(TextDecoding.formEncode($0.value))" }
                    .joined(separator: "&")
                request.httpBody = Data(body.utf8)
                let response = try await send(request)
                return response.text
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        throw lastError ?? Wenku8Error.network("网络不可用")
    }

    private func withHostFallback(
        _ hosts: [String],
        path: String,
        referer: String?,
        desktop: Bool
    ) async throws -> String {
        var lastError: Error?
        for host in hosts {
            try Task.checkCancellation()
            guard let url = URL(string: host + path) else { continue }
            do {
                var request = URLRequest(url: url)
                request.setValue(
                    "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                    forHTTPHeaderField: "Accept"
                )
                request.setValue(
                    desktop ? Self.desktopUserAgent : Self.wapUserAgent,
                    forHTTPHeaderField: "User-Agent"
                )
                if let referer {
                    request.setValue(referer, forHTTPHeaderField: "Referer")
                }
                let response = try await send(request)
                return response.text
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }
        throw lastError ?? Wenku8Error.network("网络不可用")
    }

    /// The site authenticates with `jieqiUserInfo`, **not** `PHPSESSID`.
    ///
    /// `PHPSESSID` is issued to anonymous visitors too, so treating it as the
    /// session made every visitor look signed in. Only the `jieqi*` cookies carry
    /// the account, and only they disappear on sign-out.
    public func sessionCookieValue() -> String? {
        let cookies = cookieStorage.cookies ?? []
        return cookies.first { $0.name == "jieqiUserInfo" }?.value
    }

    public func hasSession() -> Bool {
        !(sessionCookieValue() ?? "").isEmpty
    }

    /// Account name encoded in the `jieqiUserInfo` cookie, when present.
    public func sessionUserName() -> String? {
        guard let value = sessionCookieValue() else { return nil }
        return AccountParser.sessionUserName(fromCookie: value)
    }

    /// The site identifies a signed-in user purely by PHPSESSID, so signing out
    /// means dropping every cookie it issued for the wenku8 hosts.
    public func clearSessionCookies() {
        for cookie in cookieStorage.cookies ?? [] where cookie.domain.contains("wenku8") {
            cookieStorage.deleteCookie(cookie)
        }
    }

    static func isChallenge(_ data: Data, response: HTTPURLResponse? = nil) -> Bool {
        if let mitigated = response?.value(forHTTPHeaderField: "cf-mitigated"),
           !mitigated.isEmpty {
            return true
        }
        let probe = data.prefix(4096)
        guard let text = String(data: probe, encoding: .isoLatin1) else { return false }
        return text.contains("Just a moment") || text.contains("cf-mitigated")
    }

    public static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        switch nsError.code {
        case NSURLErrorNotConnectedToInternet:
            return "网络未连接，请检查网络设置"
        case NSURLErrorTimedOut:
            return "请求超时，请稍后重试"
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            return "无法解析文库域名"
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted:
            return "安全连接失败，请检查网络环境"
        case NSURLErrorCancelled:
            return "请求已取消"
        default:
            return "网络异常：\(nsError.localizedDescription)"
        }
    }
}

/// Keeps a `POST` a `POST` across permanent/method-preserving mirror redirects (301/307/308)
/// between known wenku8 domains, while allowing standard 302/303 post-login PRG redirects to
/// follow as `GET` without replaying form credentials.
final class RedirectKeeper: NSObject, URLSessionTaskDelegate {
    private static let allowedHosts: Set<String> = [
        "www.wenku8.net", "wenku8.net",
        "www.wenku8.cc", "wenku8.cc",
        "www.wenku8.com", "wenku8.com",
    ]

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard [301, 307, 308].contains(response.statusCode),
              let original = task.originalRequest,
              original.httpMethod == "POST",
              let body = original.httpBody,
              let targetHost = request.url?.host?.lowercased(),
              Self.allowedHosts.contains(targetHost) else {
            completionHandler(request)
            return
        }
        var kept = request
        kept.httpMethod = "POST"
        kept.httpBody = body
        if let contentType = original.value(forHTTPHeaderField: "Content-Type") {
            kept.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        completionHandler(kept)
    }
}
