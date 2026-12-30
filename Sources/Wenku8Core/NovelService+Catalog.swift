import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension NovelService {
    /// A ranking board, one page at a time.
    ///
    /// Boards run to hundreds of pages (the day-visit board reports 426), so a screen
    /// that fetched only page 1 showed a fraction of the list with no way to reach the
    /// rest.
    public func rankPage(_ board: RankBoard, page: Int) async throws -> NovelListPage {
        let novels = try await websiteRank(board, page: page)
        return NovelListPage(novels: novels, totalPages: nil)
    }

    /// A library category, one page at a time.
    public func libraryPage(_ category: Int, page: Int) async throws -> NovelListPage {
        let novels = try await websiteLibrary(category, page: page)
        return NovelListPage(novels: novels, totalPages: nil)
    }

    /// A search result, one page at a time.
    /// A search result as a page.
    ///
    /// Search returns everything the site has in one response, so the total is 1 and never
    /// nil: a nil total reads as "there may be more", which left the list asking for a page
    /// two that does not exist and showing 正在载入 forever.
    public func searchPage(_ query: SearchQuery, page: Int) async throws -> NovelListPage {
        let keyword = query.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return NovelListPage(novels: [], totalPages: 1) }
        if page > 1 { return NovelListPage(novels: [], totalPages: 1) }
        let novels = try await search(query)
        return NovelListPage(novels: novels, totalPages: 1)
    }

    // MARK: - Home

    /// The home screen's rows, read from the WAP home page.
    public func homeRows() async throws -> [HomeRow] {
        // The streaming path is what the UI uses; this collects the same rows for
        // callers that only want the finished list.
        return await homeRowsStreaming { _ in }
    }

    /// Legacy synchronous gather, kept for the website path only.
    private func legacyHomeRows() async throws -> [HomeRow] {
        let html = try await client.wap("/")
        let rows = WAPParser.homeSections(html)
        if rows.isEmpty {
            return try await fallbackHomeRows()
        }
        return rows
    }

    /// The home rows, fetched one after another from the top of the page downwards.
    ///
    /// Each result is handed to `onRow` as soon as it arrives, so the page fills in
    /// top-to-bottom instead of appearing all at once when the slowest section finishes.
    /// The order matters for two reasons: the banner is built from the first section, and
    /// the reader sees the top of the page first — so a section that is slow or fails
    /// must not hold up the ones above it.
    ///
    public func homeRowsStreaming(
        onRow: @escaping @Sendable (HomeRow) async -> Void
    ) async -> [HomeRow] {
        // One page is parsed, so this is all-or-nothing by nature. It must call
        // `legacyHomeRows`, not `homeRows`: the latter wraps this same function, so
        // calling it here recursed until the heap was exhausted.
        let rows = (try? await legacyHomeRows()) ?? []
        for row in rows { await onRow(row) }
        return rows
    }

    private func fallbackHomeRows() async throws -> [HomeRow] {
        var rows: [HomeRow] = []
        for section in HomeSection.allCases {
            if let items = try? await rank(section.board, page: 1), !items.isEmpty {
                rows.append(HomeRow(section: section, items: items))
            }
        }
        return rows
    }

    // MARK: - Ranking

    public func rank(_ board: RankBoard, page: Int = 1) async throws -> [NovelSummary] {
        try await websiteRank(board, page: page)
    }

    /// A board read from the website.
    private func websiteRank(_ board: RankBoard, page: Int) async throws -> [NovelSummary] {
        let path = "/article/toplist.php?sort=\(board.rawValue)&page=\(page)"
        let html = try await client.wap(path)
        if WAPParser.requiresLogin(html) {
            return try await rankedFallback(board, page: page, needsLogin: true)
        }
        let items = WAPParser.linksIn(html).uniquedByID()
        if items.isEmpty {
            return try await rankedFallback(board, page: page, needsLogin: false)
        }
        return items
    }

    /// The desktop ranking, or a message saying why there is none.
    ///
    /// The yearly ranking used to be substituted here, which made an unreadable board look
    /// like a board — the wrong books under the wrong title. A board that cannot be read
    /// now says so.
    private func rankedFallback(
        _ board: RankBoard,
        page: Int,
        needsLogin: Bool
    ) async throws -> [NovelSummary] {
        if let items = try? await desktopRank(board, page: page), !items.isEmpty {
            return items
        }
        if needsLogin {
            throw Wenku8Error.unavailable("排行榜需要登录文库账号后才能查看，请先登录。")
        }
        throw Wenku8Error.unavailable("排行榜暂时无法访问，请稍后再试")
    }

    public func desktopRank(_ board: RankBoard, page: Int = 1) async throws -> [NovelSummary] {
        let path = "/modules/article/toplist.php?sort=\(board.rawValue)&page=\(page)"
        let html = try await client.desktop(path)
        guard !DesktopParser.isPlaceholder(html) else { return [] }
        return DesktopParser.novelCards(html)
    }

    public func sugoi(year: Int) async throws -> SugoiParser.Year {
        let html = try await client.desktop("/zt/sugoi/\(year).php")
        guard !DesktopParser.isPlaceholder(html) else {
            throw Wenku8Error.unavailable("榜单页面暂时无法访问")
        }
        let parsed = SugoiParser.parse(html, year: year)
        guard !parsed.allBooks.isEmpty else {
            throw Wenku8Error.unavailable("\(year) 年度榜单暂时无法访问")
        }
        return parsed
    }

    // MARK: - Tags

    /// A tag's book list, read from the site's tag page.
    public func novels(tag: String, page: Int = 1, sort: TagSort = .updated) async throws -> NovelListPage {
        let name = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw Wenku8Error.unavailable("标签为空") }
        guard let encoded = TextDecoding.formEncodeGBK(name) else {
            throw Wenku8Error.unavailable("这个标签无法打开，请稍后再试")
        }
        let html = try await client.desktop(
            "/modules/article/tags.php?t=\(encoded)&page=\(page)&v=\(sort.value)"
        )
        if AccountParser.isDesktopLoginPage(html) {
            throw Wenku8Error.needLogin
        }
        let parsed = DesktopParser.tagPage(html)
        return NovelListPage(novels: parsed.novels, totalPages: parsed.totalPages)
    }

    /// The website homepage's book blocks.
    ///
    /// The homepage needs a session: anonymous visitors are redirected to the login form.
    public func exploreBlocks() async throws -> [DesktopParser.HomeBlock] {
        let html = try await client.desktop("/index.php")
        if AccountParser.isDesktopLoginPage(html) {
            throw Wenku8Error.needLogin
        }
        let blocks = DesktopParser.homeBlocks(html)
        guard !blocks.isEmpty else {
            throw Wenku8Error.unavailable("首页暂时无法读取，请稍后再试。")
        }
        return blocks
    }

    /// The site's tag cloud page: its groups of tags and its explanation of the service.
    ///
    /// Both live on the same page, so they come back together and are cached together.
    public struct TagCloudPage: Sendable {
        public var groups: [DesktopParser.TagGroup]
        public var guide: DesktopParser.TagGuide?
    }

    public func tagCloudPage() async throws -> TagCloudPage {
        let html = try await client.desktop("/modules/article/tags.php")
        if AccountParser.isDesktopLoginPage(html) {
            throw Wenku8Error.needLogin
        }
        let groups = DesktopParser.tagCloudGroups(html)
        guard !groups.isEmpty else {
            throw Wenku8Error.unavailable("标签页暂时无法读取，请稍后再试。")
        }
        return TagCloudPage(groups: groups, guide: DesktopParser.tagGuide(html))
    }

    /// The heat ranking page (`/top.php`): twenty columns, one per library and measure.
    ///
    /// The page needs a session.
    public func heatBoards() async throws -> [DesktopParser.HeatBoard] {
        let html = try await client.desktop("/top.php")
        if AccountParser.isDesktopLoginPage(html) {
            throw Wenku8Error.needLogin
        }
        let boards = DesktopParser.heatBoards(html)
        guard !boards.isEmpty else {
            throw Wenku8Error.unavailable("热度排名暂时无法读取，请稍后再试。")
        }
        return boards
    }

    /// Every tag the site publishes, from its tag cloud.
    public func tagCloud() async throws -> [String] {
        let html = try await client.desktop("/modules/article/tags.php")
        if AccountParser.isDesktopLoginPage(html) {
            throw Wenku8Error.needLogin
        }
        return DesktopParser.tagCloud(html)
    }

    public func library(_ category: Int, page: Int = 1) async throws -> [NovelSummary] {
        return try await websiteLibrary(category, page: page)
    }

    /// A category read from the website.
    private func websiteLibrary(_ category: Int, page: Int) async throws -> [NovelSummary] {
        let path = "/article/sortlist.php?class=\(category)&page=\(page)"
        let html = try await client.wap(path)
        if WAPParser.requiresLogin(html) {
            // The library listing is session-only on every mirror, so report the real
            // reason instead of substituting an unrelated ranking.
            throw Wenku8Error.needLogin
        }
        return WAPParser.linksIn(html).uniquedByID()
    }

    /// Library categories, read from the site's sort page.
    public func categories() async throws -> [LibraryCategory] {
        let html = try await client.wap("/article/sort.php")
        let list = WAPParser.libraryCategories(html)
        return list.isEmpty ? LibraryCategory.all : list
    }

    // MARK: - Search

    public func search(_ query: SearchQuery) async throws -> [NovelSummary] {
        let keyword = query.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return [] }
        let fields = [
            "action": "search",
            "searchtype": query.field.parameter,
            "searchkey": keyword,
        ]
        var lastError: Error?
        // An answer that arrives and lists nothing is a real answer: the search ran and
        // found nothing. Counting it as a failure meant an ordinary empty search ended by
        // throwing the last host's "no results" at the reader as an error.
        var answered = false
        // The chosen mirror first, then the others. That order matters more for a POST than
        // anywhere else: an alias that answers 301 turns this into a GET and drops the search
        // fields, so a mirror that redirects must not be preferred. Whether `.cc` redirects
        // depends on the network the reader is on — it serves pages itself on some and
        // redirects to `.net` on others — so the choice is left to the fallback order rather
        // than resolved in advance.
        for host in client.endpoints.wapHosts {
            guard let url = URL(string: host + "/article/search.php") else { continue }
            do {
                let response = try await client.post(url, fields: fields)
                if WAPParser.requiresLogin(response.text) {
                    throw Wenku8Error.needLogin
                }
                answered = true
                let items = WAPParser.linksIn(response.text).uniquedByID()
                if !items.isEmpty { return items }
            } catch {
                lastError = error
            }
        }

        if let items = try? await desktopSearch(keyword: keyword, field: query.field) {
            answered = true
            if !items.isEmpty { return items.uniquedByID() }
        }
        // Something answered and listed nothing, so the result is empty rather than broken.
        if answered { return [] }
        if let error = lastError { throw error }
        return []
    }

    private func desktopSearch(keyword: String, field: SearchQuery.Field) async throws -> [NovelSummary] {
        let path = "/modules/article/search.php?searchtype=\(field.parameter)"
            + "&searchkey=\(TextDecoding.formEncode(keyword))"
        let html = try await client.desktop(path)
        return DesktopParser.novelCards(html)
    }

    public func suggest(_ keyword: String) async throws -> [NovelSummary] {
        try await search(SearchQuery(keyword: keyword, field: .title))
    }

}
