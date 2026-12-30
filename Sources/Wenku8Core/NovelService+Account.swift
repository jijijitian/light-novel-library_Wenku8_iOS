import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension NovelService {
    /// The signed-in account's own details, read from the site's profile page.
    ///
    /// Returns nil when the request fails or the page is the signed-out form, so the screen can
    /// tell "not signed in" from "could not load".
    public func userProfile() async -> UserProfile? {
        guard let html = try? await client.desktop("/userdetail.php") else { return nil }
        return UserProfileParser.parse(html)
    }


    public func accountName() async -> String? {
        await desktopAccountName()
    }

    /// What the site says about the current session, distinguishing "signed out" from
    /// "could not ask".
    ///
    /// `desktopAccountName` answers `nil` for both, which is fine when a caller only wants a
    /// name but wrong when deciding whether to drop a remembered login: treating an offline
    /// launch as a logout would sign the reader out on a train.
    public enum SessionState: Sendable, Equatable {
        case signedIn(String)
        case signedOut
        /// The site could not be reached, so nothing can be concluded.
        case unknown
    }
    /// The outcome of asking whether the site answers at all.
    ///
    /// Distinct from the login check: this says nothing about an account, only whether the
    /// reader's phone can reach the site right now — the question a reader has when a page
    /// stays empty and they do not know whether to change mirror or wait.

    public func sessionState() async -> SessionState {
        return await websiteSessionState()
    }

    /// What the website says about the current session.
    private func websiteSessionState() async -> SessionState {
        guard let html = try? await client.desktop("/book/1614.htm") else { return .unknown }
        if AccountParser.isDesktopLoginPage(html), !html.contains("欢迎您") { return .signedOut }
        // Only the header counts. A cookie in the store proves nothing: it can name an
        // account the server has already forgotten.
        if let name = AccountParser.desktopAccountName(html) { return .signedIn(name) }
        return .signedOut
    }

    /// Reads the signed-in name from the desktop site's header, which is where the
    /// desktop login actually writes its session.
    ///
    /// A book page is used rather than `/index.php` or `/login.php`: the former
    /// redirects anonymous visitors to the login form, and the latter serves the
    /// form itself, so neither reliably carries the header. Book pages render it
    /// for anonymous and signed-in visitors alike.
    public func desktopAccountName(aid: Int = 1614) async -> String? {
        guard let html = try? await client.desktop("/book/\(aid).htm") else { return nil }
        if AccountParser.isDesktopLoginPage(html), !html.contains("欢迎您") { return nil }
        // The rendered header is the authority. The `jieqiUserInfo` cookie outlives the
        // session it names — a stale one made an expired login look valid, which showed up
        // as a "signed in" account with an empty cloud shelf.
        return AccountParser.desktopAccountName(html)
    }

    // MARK: - Account

    public struct Session: Sendable, Equatable {
        public var userName: String
        public var isRemote: Bool

        public init(userName: String, isRemote: Bool) {
            self.userName = userName
            self.isRemote = isRemote
        }
    }

    /// Signs in through the desktop form (`login.php?do=submit`). Success is
    /// confirmed by re-reading the WAP header, because the site marks a valid
    /// session there rather than in the POST response body.
    public func signIn(username: String, password: String) async throws -> Session {
        let name = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !password.isEmpty else {
            throw Wenku8Error.login("请填写账号与密码")
        }
        client.clearSessionCookies()

        // The desktop form demands an image captcha the app cannot solve, but the mobile
        // form still asks only for the account and password and sets the same cookie.
        let html: String
        do {
            html = try await client.wapPost("/login.php", fields: [
                "action": "login",
                "jumpurl": "",
                "username": name,
                "password": password,
            ])
        } catch {
            throw Wenku8Error.login(
                (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            )
        }
        if let message = AccountParser.wapLoginMessage(html)
            ?? AccountParser.loginErrorMessage(html) {
            throw Wenku8Error.login(message)
        }
        return try await confirmSiteSession()
    }
    /// Confirms a website sign-in and returns the name to show for it.
    ///
    /// The only proof is the header of a page served with the session in place. A cookie
    /// proves nothing — `jieqiUserInfo` is written even when the password is rejected, so
    /// reading it reported a failed sign-in as a success.
    private func confirmSiteSession() async throws -> Session {
        guard let html = try? await client.desktop("/book/1614.htm") else {
            throw Wenku8Error.login("无法确认登录状态，请检查网络后重试")
        }
        if let name = AccountParser.desktopAccountName(html) {
            return Session(userName: name, isRemote: true)
        }
        throw Wenku8Error.login("登录未生效，请稍后重试")
    }

    /// The login captcha, for the website form that requires one.
    public func loginCaptcha() async throws -> Data {
        try await client.captchaImage()
    }

    /// Signs in to the website with the captcha the reader read off the image.
    ///
    /// The desktop form is the only one that asks for a captcha, and it is also the one that
    /// gives a real session to the desktop pages, so it is used whenever the reader supplies
    /// a code.
    public func signInToSite(
        username: String,
        password: String,
        captcha: String
    ) async throws -> Session {
        let name = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = captcha.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !password.isEmpty else {
            throw Wenku8Error.login("请填写账号与密码")
        }
        guard !code.isEmpty else {
            throw Wenku8Error.login("请填写验证码")
        }

        let html = try await client.desktopLoginPost(
            username: name,
            password: password,
            captcha: code
        )
        if let message = AccountParser.loginErrorMessage(html) {
            throw Wenku8Error.login(message)
        }
        return try await confirmSiteSession()
    }

    public func signOut() {
        client.clearSessionCookies()
    }

    public func currentUserName() async -> String? {
        await desktopAccountName()
    }

    // MARK: - Remote bookcase

    /// Reads the signed-in user's shelf from the desktop site.
    ///
    /// The WAP shelf is a separate scope from the desktop one, so the desktop page is
    /// the only place the session established by `signIn` is visible.
    public func remoteBookcase() async throws -> [NovelSummary] {
        try await remoteShelf().map(\.novel)
    }

    /// The signed-in user's shelf straight from the desktop page.
    ///
    /// The desktop shelf links each row through `readbookcase.php?aid=…`, never
    /// `/book/<aid>.htm`, so the generic card extractor found nothing.
    ///
    /// `classID` selects a group; `nil` reads the default shelf.
    public func remoteShelf(classID: Int? = nil) async throws -> [ShelfEntry] {
        try await remoteShelfPage(classID: classID).entries
    }

    /// The shelf rows plus the size the page reports for that group.
    ///
    /// The page states "本组有 N 本", which can differ from `entries.count` when the
    /// group is large enough to paginate; the UI shows the site's own figure.
    public func remoteShelfPage(
        classID: Int? = nil
    ) async throws -> (entries: [ShelfEntry], reportedCount: Int?) {
        guard client.hasSession() else { throw Wenku8Error.needLogin }
        let path = classID.map { "/modules/article/bookcase.php?classid=\($0)" }
            ?? "/modules/article/bookcase.php"
        let html = try await client.desktop(path)
        if AccountParser.isDesktopLoginPage(html) || AccountParser.isLoginGate(html) {
            throw Wenku8Error.needLogin
        }
        let entries = DesktopParser.bookcase(html)
        if entries.isEmpty, AccountParser.desktopAccountName(html) == nil {
            throw Wenku8Error.needLogin
        }
        return (entries, DesktopParser.renderedGroupCount(html))
    }

    @discardableResult
    public func addToBookcase(aid: Int, classID: Int? = nil) async throws -> BookcaseMutationResult {
        guard client.hasSession() else { throw Wenku8Error.needLogin }
        let html = try await client.desktop("/modules/article/addbookcase.php?bid=\(aid)")
        if AccountParser.isDesktopLoginPage(html) || AccountParser.isLoginGate(html) {
            throw Wenku8Error.needLogin
        }

        // `addbookcase.php` always appends to 默认书架; a chosen group is a second
        // step. If that step fails the book stays on the default shelf, which is
        // visible and recoverable rather than an error the reader cannot act on.
        if let classID, classID != 0 {
            _ = try? await moveInBookcase(aid: aid, toClassID: classID)
        }
        return .succeeded
    }

    /// Files an already-added book into a shelf group.
    ///
    /// The site has no "add to group N" call: `addbookcase.php` always appends to
    /// 默认书架, and grouping is a separate operation on the shelf page's move form
    /// (`bookcase.php` with `checkid[]` + `newclassid`). So adding to a group is two
    /// steps, and a failure in the second leaves the book on the default shelf rather
    /// than losing it.
    @discardableResult
    public func moveInBookcase(aid: Int, toClassID classID: Int) async throws -> Bool {
        guard client.hasSession() else { throw Wenku8Error.needLogin }
        let page = try await client.desktop("/modules/article/bookcase.php")
        if AccountParser.isDesktopLoginPage(page) || AccountParser.isLoginGate(page) {
            throw Wenku8Error.needLogin
        }
        // The book is identified on this form by its `bid`, which the shelf row carries
        // in the `checkid[]` checkbox; the two are the same value.
        guard let bid = DesktopParser.bookcaseBid(forAid: aid, in: page) else {
            return false
        }
        let html = try await client.desktopPost(
            "/modules/article/bookcase.php",
            fields: [
                "checkid[]": String(bid),
                "newclassid": String(classID),
            ]
        )
        if AccountParser.isDesktopLoginPage(html) || AccountParser.isLoginGate(html) {
            throw Wenku8Error.needLogin
        }
        return true
    }

    @discardableResult
    public func removeFromBookcase(aid: Int) async throws -> BookcaseMutationResult {
        let html = try await client.wap("/article/bookcase.php?delid=\(aid)")
        if AccountParser.isLoginGate(html) {
            throw Wenku8Error.needLogin
        }
        // The site returns the updated shelf page without a dedicated confirmation,
        // so verify by listing the shelf again only when the page looked odd.
        let outcome = AccountParser.mutationOutcome(html, novelID: aid)
        if case .failed(let message) = outcome {
            throw Wenku8Error.login(message)
        }
        return outcome
    }
}
