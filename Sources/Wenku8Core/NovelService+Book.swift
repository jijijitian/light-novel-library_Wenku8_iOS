import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension NovelService {
    // MARK: - Detail

    /// The cached detail for a book, if one is stored. Never touches the network.
    public func cachedDetail(aid: Int) async -> NovelDetail? {
        guard let entry = await offline.entry(for: aid) else { return nil }
        guard var cached = entry.detail else { return nil }
        cached.coverURL = await offline.coverURL(for: aid) ?? cached.coverURL
        return cached
    }

    /// Fetches a book's detail and caches it.
    ///
    /// Every book the reader opens is cached, not only downloaded ones: opening a book is
    /// the clearest statement that they care about it, and it makes the second visit
    /// instant and the offline visit possible.
    public func fetchDetail(aid: Int) async throws -> NovelDetail {
        let online = try await onlineDetail(aid: aid)
        await offline.refreshDetail(online)
        // Cover and catalogue are part of what the page shows, so they are cached with it
        // rather than left to be re-fetched on the next visit.
        if let cover = online.coverURL, let data = try? await fetchImage(cover) {
            let file = await offline.saveCover(data, for: aid, remote: cover)
            await offline.attachCover(file, for: aid)
        }
        if let volumes = try? await onlineVolumes(aid: aid) {
            await offline.cacheVolumes(volumes, for: aid)
        }
        return online
    }

    /// Caches a book's metadata, cover image and catalogue together.
    ///
    /// The three travel as one unit: a page with a title and no cover or contents is half a
    /// page, and all three come from separate requests that would otherwise each have to
    /// be remembered.
    /// Downloads an image via the client so HTTP status and image bytes are validated.
    func fetchImage(_ url: URL) async throws -> Data {
        try await client.imageData(url)
    }

    /// Re-reads one book's public information — title, author, blurb, cover.
    ///
    /// One request, unlike `fetchDetail`, which also pulls the catalogue: a shelf refresh
    /// only needs what the row shows.
    @discardableResult
    public func refreshBookInfo(aid: Int) async -> NovelDetail? {
        guard let detail = try? await onlineDetail(aid: aid) else { return nil }
        await offline.refreshDetail(detail)
        if let cover = detail.coverURL, let data = try? await fetchImage(cover) {
            let file = await offline.saveCover(data, for: aid, remote: cover)
            await offline.attachCover(file, for: aid)
        }
        return detail
    }

    /// Saves a book's cover image if it is not already on disk.
    ///
    /// Used for shelf books, whose rows showed a remote image every single time.
    @discardableResult
    public func cacheCover(aid: Int, coverURL: URL?) async -> Bool {
        if await offline.storedCoverURL(for: aid) != nil { return true }
        guard let coverURL, let data = try? await fetchImage(coverURL) else { return false }
        return await offline.saveCover(data, for: aid, remote: coverURL) != nil
    }

    /// Caches a book's cover if it is missing, leaving everything else alone.
    ///
    /// A book cached before covers were stored shows a remote image every time it is
    /// opened — visible, but never held. This fills that gap once.
    public func ensureCachedCover(aid: Int) async {
        guard await offline.coverURL(for: aid) == nil else { return }
        let detail = await offline.entry(for: aid)?.detail
        guard let cover = detail?.coverURL, let data = try? await fetchImage(cover) else { return }
        let file = await offline.saveCover(data, for: aid, remote: cover)
        await offline.attachCover(file, for: aid)
    }

    /// Caches a book's metadata, cover and catalogue, fetching only what is missing.
    ///
    /// Each piece is skipped when it is already stored, so re-fetching a record that is
    /// already on disk does not cost another request.
    public func cacheDetailFully(aid: Int) async {
        guard await MetadataFetchRegistry.shared.begin(aid) else { return }
        await performCacheDetail(aid: aid)
        await MetadataFetchRegistry.shared.end(aid)
    }

    private func performCacheDetail(aid: Int) async {
        let stored = await offline.entry(for: aid)

        let detail: NovelDetail
        if let existing = stored?.detail {
            detail = existing
        } else if let fetched = try? await onlineDetail(aid: aid) {
            detail = fetched
        } else {
            return
        }

        var coverFile = stored?.coverFile
        if coverFile == nil, let cover = detail.coverURL,
           let data = try? await fetchImage(cover) {
            coverFile = await offline.saveCover(data, for: aid, remote: cover)
        }
        await offline.cacheMetadata(detail, coverFile: coverFile)

        if await offline.cachedVolumes(for: aid) == nil,
           let volumes = try? await onlineVolumes(aid: aid) {
            await offline.cacheVolumes(volumes, for: aid)
        }
    }

    public func detail(aid: Int) async throws -> NovelDetail {
        do {
            let online = try await onlineDetail(aid: aid)
            // A successful fetch refreshes the cached copy, so a book opened online shows
            // current information next time it is opened offline.
            await offline.refreshDetail(online)
            return online
        } catch {
            // Offline: hand back the whole record that was stored on download, not a
            // title-and-placeholder shell. Every field the detail screen draws comes back.
            if let entry = await offline.entry(for: aid) {
                if let cached = entry.detail {
                    var result = cached
                    result.coverURL = await offline.coverURL(for: aid) ?? cached.coverURL
                    return result
                }
                return NovelDetail(
                    id: aid,
                    title: entry.title,
                    author: entry.author ?? "",
                    intro: "已下载到本机，可离线阅读。",
                    coverURL: await offline.coverURL(for: aid)
                )
            }
            throw error
        }
    }

    private func onlineDetail(aid: Int) async throws -> NovelDetail {
        return try await websiteDetail(aid: aid)
    }
    /// A book's detail read from the website.
    private func websiteDetail(aid: Int) async throws -> NovelDetail {
        let html = try await client.wap("/article/articleinfo.php?id=\(aid)")
        var detail = WAPParser.novelDetail(html, aid: aid)
        var desktopBookHTML: String?
        if detail.title.isEmpty {
            let desktop = try await client.desktop("/book/\(aid).htm")
            desktopBookHTML = desktop
            detail = DesktopParser.novelDetail(desktop, aid: aid)
        }
        // Fetch `/book/<aid>.htm` at most once per call and reuse it for both delisting and tags.
        var cachedTags = detail.tags
        if cachedTags == nil {
            cachedTags = await offline.entry(for: aid)?.detail?.tags
        }
        if desktopBookHTML == nil {
            desktopBookHTML = try? await client.desktop("/book/\(aid).htm")
        }
        if let book = desktopBookHTML {
            detail.isRestricted = DesktopParser.isDelisted(book)
            if detail.tags == nil {
                detail.tags = cachedTags ?? DesktopParser.tags(book)
            }
        } else if detail.tags == nil {
            detail.tags = cachedTags
        }
        return detail
    }

    /// A book's catalogue, from the cache when one is stored.
    ///
    /// The catalogue is part of the metadata, so a book opened once is complete offline;
    /// reaching the network on every visit would defeat that.
    public func cachedVolumes(aid: Int) async -> [Volume]? {
        await offline.cachedVolumes(for: aid)
    }

    /// Fetches a catalogue and stores it with the book's metadata.
    public func fetchVolumes(aid: Int) async throws -> [Volume] {
        let volumes = try await onlineVolumes(aid: aid)
        await offline.cacheVolumes(volumes, for: aid)
        return volumes
    }

    public func volumes(aid: Int) async throws -> [Volume] {
        if let cached = await offline.cachedVolumes(for: aid) {
            return cached
        }
        do {
            return try await fetchVolumes(aid: aid)
        } catch {
            // Offline: rebuild the catalogue from the downloaded manifest so the
            // reader can still navigate a cached book.
            if let entry = await offline.entry(for: aid), !entry.chapterIDs.isEmpty {
                let chapters = entry.chapterIDs.map {
                    ChapterLink(id: $0, title: entry.chapterTitles[$0] ?? "第 \($0) 章")
                }
                return [Volume(id: "0", title: "已缓存", chapters: chapters)]
            }
            throw error
        }
    }


    private func onlineVolumes(aid: Int) async throws -> [Volume] {
        // The desktop catalogue first: its rows carry each volume's download id
        // (`<td class="vcss" vid="10326">`), which the mobile catalogue does not have at all
        // — it marks volumes with `〖第一卷〗` and nothing else, so every volume came back
        // numbered from zero and every download address was wrong.
        do {
            let volumes = try await desktopVolumes(aid: aid)
            if !volumes.isEmpty { return volumes }
        } catch {
            // Fall through to the mobile catalogue when the desktop page is unavailable.
        }
        return try await wapVolumes(aid: aid)
    }
    private func wapVolumes(aid: Int) async throws -> [Volume] {
        var all: [Volume] = []
        var page = 1
        var totalPages = 1
        repeat {
            let html = try await client.wap("/article/readbook.php?aid=\(aid)&page=\(page)")
            if WAPParser.requiresLogin(html) {
                throw Wenku8Error.needLogin
            }
            let parsed = WAPParser.volumes(html)
            all.append(contentsOf: parsed)
            (page, totalPages) = WAPParser.pagination(html)
            page += 1
            if page > 200 { break }
        } while page <= totalPages
        return Self.mergeVolumes(all)
    }

    /// Desktop catalogue fallback (`/novel/<group>/<aid>/index.htm`).
    ///
    /// The group is `max(0, aid / 1000)`, matching the site's own folder layout: books with
    /// an id below 1000 live in `/novel/0/`, which a `max(1, …)` turned into a 404.
    /// Some books are only reachable this way, so an empty WAP catalogue must not
    /// be reported as "this book has no chapters".
    private func desktopVolumes(aid: Int) async throws -> [Volume] {
        let group = max(0, aid / 1000)
        let html = try await client.desktop("/novel/\(group)/\(aid)/index.htm")
        if DesktopParser.isPlaceholder(html) { return [] }
        return Self.mergeVolumes(DesktopParser.volumes(html))
    }

    /// Merges the volume fragments returned by each catalogue page.
    ///
    /// A volume that spans a page boundary arrives twice, and re-appending its
    /// chapters verbatim would produce duplicate `ChapterLink` ids. SwiftUI's
    /// `ForEach` treats a duplicate id as a fatal error, so chapters are deduped
    /// by id while the order is preserved.
    static func mergeVolumes(_ volumes: [Volume]) -> [Volume] {
        var merged: [Volume] = []
        var seenChapters = Set<Int>()
        for volume in volumes {
            if let last = merged.last, last.title == volume.title {
                var updated = last
                for chapter in volume.chapters where seenChapters.insert(chapter.id).inserted {
                    updated.chapters.append(chapter)
                }
                merged[merged.count - 1] = updated
            } else {
                var copy = volume
                var chapters: [ChapterLink] = []
                for chapter in volume.chapters where seenChapters.insert(chapter.id).inserted {
                    chapters.append(chapter)
                }
                // The id is left as it came: it is the volume's download address, read from
                // the catalogue row. Renumbering it here by position was what made every
                // volume address wrong, and left a stored catalogue that could not be used
                // for a download at all.
                copy.chapters = chapters
                merged.append(copy)
            }
        }
        return merged.filter { !$0.chapters.isEmpty }
    }

    /// One page of a book's reviews.
    ///
    /// The list is paged — a popular book runs to hundreds of pages — so the page count
    /// comes back with the rows and the caller decides when to ask for the next one.
    public func reviews(aid: Int, page: Int = 1, force: Bool = false) async throws -> ReviewPage {
        // Cached first, like the blurb and the catalogue: the stored page appears at once
        // and only a deliberate refresh goes to the site.
        if !force, let cached = await offline.cachedReviews(for: aid) {
            let total = await offline.cachedReviewPages(for: aid) ?? 1
            let stored = await offline.cachedReviewPage(for: aid)
            // Page one is always worth showing; a deeper page is only useful when it is the
            // one being asked for.
            if page == 1 || page == stored {
                return ReviewPage(
                    reviews: cached,
                    page: stored,
                    totalPages: total,
                    isCached: true
                )
            }
        }
        do {
            let html = try await client.wap("/article/reviews.php?aid=\(aid)&type=all&page=\(page)")
            if WAPParser.requiresLogin(html) {
                throw Wenku8Error.needLogin
            }
            let reviews = WAPParser.reviews(html)
            let pagination = WAPParser.reviewPagination(html)
            // The first page joins the book's metadata, so a book opened offline still
            // says what readers made of it.
            // Every page that is fetched joins the stored list, so what was read stays
            // readable: a page-one-only cache meant scrolling loaded pages that were thrown
            // away the next time the list opened.
            await storeReviews(reviews, aid: aid, page: page, totalPages: pagination?.total ?? page)
            return ReviewPage(
                reviews: reviews,
                page: page,
                totalPages: pagination?.total ?? page
            )
        } catch {
            // Offline, or the site refused: the stored first page is better than an empty
            // screen, and the reader can still see what was said.
            if page == 1, let cached = await offline.cachedReviews(for: aid) {
                return ReviewPage(reviews: cached, page: 1, totalPages: 1)
            }
            throw error
        }
    }

    /// Stores one page of reviews, appending to what is already held.
    private func storeReviews(
        _ reviews: [NovelReview],
        aid: Int,
        page: Int,
        totalPages: Int
    ) async {
        guard !reviews.isEmpty else { return }
        let stored = page == 1 ? [] : (await offline.cachedReviews(for: aid) ?? [])
        let known = Set(stored.map(\.id))
        let merged = stored + reviews.filter { !known.contains($0.id) }
        await offline.cacheReviews(merged, for: aid, page: page, totalPages: totalPages)
    }
    /// One page of a review thread.
    ///
    /// Threads page too — a popular one runs to a hundred pages — so the caller gets the
    /// floor list together with the page count.
    public func reviewPosts(rid: Int, page: Int = 1) async throws -> ReviewThread {
        let html = try await client.wap("/article/reviewshow.php?rid=\(rid)&page=\(page)")
        let parsed = WAPParser.reviewPosts(html)
        let pagination = WAPParser.reviewPagination(html)
        return ReviewThread(
            topic: parsed.topic,
            posts: parsed.posts,
            page: page,
            totalPages: pagination?.total ?? page
        )
    }


    /// A page of a review thread.
    public struct ReviewThread: Sendable {
        public var topic: String
        public var posts: [ReviewPost]
        public var page: Int
        public var totalPages: Int

        public init(topic: String, posts: [ReviewPost], page: Int, totalPages: Int) {
            self.topic = topic
            self.posts = posts
            self.page = page
            self.totalPages = totalPages
        }
    }

    /// A page of a book's review list.
    public struct ReviewPage: Sendable {
        public var reviews: [NovelReview]
        public var page: Int
        public var totalPages: Int
        /// True when the page came from the store rather than the site, so the caller knows
        /// to show it at once and refresh behind it.
        public var isCached: Bool

        public init(
            reviews: [NovelReview],
            page: Int,
            totalPages: Int,
            isCached: Bool = false
        ) {
            self.reviews = reviews
            self.page = page
            self.totalPages = totalPages
            self.isCached = isCached
        }
    }

}
