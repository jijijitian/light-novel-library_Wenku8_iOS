import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension NovelService {
    // MARK: - Restricted books (download-only)

    /// The per-volume text download the site still serves for a delisted book.
    ///
    /// A book taken down "at rights holders' request" has no readable pages, but its text is
    /// still published one volume at a time:
    ///
    ///     https://dl.wenku8.com/packtxt.php?aid=<aid>&vid=<vid>&type=gbk
    ///
    /// `type=gbk` is the encoding actually written, despite the response saying `utf-8`; the
    /// bytes are decoded with the app's GBK table.
    public static func textPackURL(aid: Int, vid: Int) -> URL? {
        URL(string: "https://dl.wenku8.com/packtxt.php?aid=\(aid)&vid=\(vid)&type=gbk")
    }

    /// Deduplicates concurrent `packtxt.php` downloads for the same `(aid, vid)` so
    /// opening a restricted chapter while its volume is already downloading shares one
    /// network transfer instead of fetching hundreds of kilobytes twice.
    private actor TextPackFetchRegistry {
        static let shared = TextPackFetchRegistry()
        private var inFlight: [String: Task<Data, Error>] = [:]

        func fetch(
            key: String,
            operation: @escaping @Sendable () async throws -> Data
        ) async throws -> Data {
            if let existing = inFlight[key] {
                return try await existing.value
            }
            let task = Task<Data, Error> {
                try await operation()
            }
            inFlight[key] = task
            defer { inFlight.removeValue(forKey: key) }
            return try await task.value
        }
    }

    /// Fetches raw `packtxt.php` bytes with in-flight deduplication and a long timeout.
    func fetchTextPackData(aid: Int, vid: Int) async throws -> Data {
        guard let url = Self.textPackURL(aid: aid, vid: vid) else { return Data() }
        let client = self.client
        let referer = SiteDomain.current.webURL("/book/\(aid).htm").absoluteString
        let key = "\(aid):\(vid)"
        return try await TextPackFetchRegistry.shared.fetch(key: key) {
            let response = try await client.get(url, referer: referer, timeout: 120)
            return response.data
        }
    }

    /// Downloads one volume's pack and splits it into chapters.
    public func downloadedVolume(
        aid: Int,
        vid: Int,
        volumeName: String? = nil
    ) async throws -> TextPackParser.ParsedVolume? {
        // A volume pack is a few hundred kilobytes and this host is usually fast, but it
        // stalls often enough that the session's default timeout cut a download off midway —
        // a truncated pack then parsed as a volume with fewer chapters than the catalogue
        // lists. The longer limit is headroom, not a fixed wait.
        let data = try await fetchTextPackData(aid: aid, vid: vid)
        guard !data.isEmpty else { return nil }
        return TextPackParser.parse(TextDecoding.decode(data), volumeName: volumeName)
    }

    /// Whether the site's book page carries the delisting notice.
    /// Whether the book is delisted.
    ///
    /// The answer is already stored with the book's metadata, which the detail screen fills
    /// in before any chapter can be opened, so no request is made here. A book with no stored
    /// metadata has not been opened through the detail screen and is treated as ordinary.
    /// Whether a cached chapter still matches the catalogue's title for it.
    ///
    /// An earlier build matched a volume's chapters to the pack by position but took the pack's
    /// first heading as the requested chapter even when the pack started earlier, so a volume
    /// could be stored one place out — every chapter holding its neighbour's text. Those files
    /// looked cached and were never replaced. Comparing the title catches them, and a mismatch
    /// sends the chapter back through the fetch that writes it correctly.
    /// Whether every picture a chapter refers to is on disk, checked without awaiting.
    private func picturesAreStored(_ content: ChapterContent, aid: Int) -> Bool {
        for case let .image(url) in content.blocks {
            if offline.storedImageURLSync(for: aid, remote: url) == nil { return false }
        }
        return true
    }

    /// The catalogue's title for a chapter, or nil when no catalogue is stored.
    private func catalogueTitle(aid: Int, cid: Int) async -> String? {
        guard let volumes = await offline.cachedVolumes(for: aid) else { return nil }
        return volumes.flatMap(\.chapters).first { $0.id == cid }?.title
    }

    /// Whether every picture a chapter refers to is on disk.
    ///
    /// A chapter stored from the illustration service holds addresses; the bytes are written
    /// alongside it. A copy whose pictures are missing would render as empty boxes offline.
    /// An empty cached chapter of a delisted book is not a usable answer.
    ///
    /// The volume pack carries no pictures, so an illustration chapter used to be stored as an
    /// empty page; those files are still on devices that ran that build. Treating one as a miss
    /// sends it to the illustration service, which is what can actually fill it.
    private func cacheMatchesCatalogue(_ cached: ChapterContent, aid: Int, cid: Int) async -> Bool {
        guard let volumes = await offline.cachedVolumes(for: aid),
              let link = volumes.flatMap(\.chapters).first(where: { $0.id == cid })
        else { return true }
        return cached.title == link.title
    }

    /// Whether reading this book goes through the pack path, for a caller that wants to say
    /// so before the work starts.
    public func isRestricted(_ aid: Int) async -> Bool {
        await isDelistedBook(aid: aid)
    }

    /// Whether the book is delisted.
    ///
    /// The stored metadata answers it once the detail screen has run, which is the usual
    /// case. Without it the answer is read from the book page: assuming "not delisted" sent a
    /// delisted book down the reading path, which answers with the site's copyright notice and
    /// reported that as a failure to load.
    private func isDelistedBook(aid: Int) async -> Bool {
        // A stored book record answers this: the detail screen wrote it, and the value it
        // holds is the answer — `false` included. Reading the book page instead cost one
        // request per chapter, on every book, to relearn what was already on disk.
        if let detail = await offline.entry(for: aid)?.detail { return detail.isRestricted }
        return await isDelisted(aid: aid)
    }


    public func isDelisted(aid: Int) async -> Bool {
        guard let book = try? await client.desktop("/book/\(aid).htm") else { return false }
        return DesktopParser.isDelisted(book)
    }

    /// One chapter of a delisted book, from its volume download.
    ///
    /// The catalogue built from the index page keeps the chapter ids the site assigned, and a
    /// volume's id is one less than its first chapter's, so the chapter can be found again
    /// by asking for that volume's pack and matching the position within it.
    /// One chapter of a delisted book.
    ///
    /// `packtxt.php` takes the chapter's own id as `vid` and answers with that chapter's
    /// text — sometimes just the chapter, sometimes from it to the end of the volume, so the
    /// response is cut at its headings. That makes a chapter addressable directly, without
    /// knowing which volume it belongs to or what the volume's id is.
    /// One chapter of a delisted book, storing the whole volume it arrives in.
    ///
    /// The pack endpoint answers with the requested chapter **and every chapter after it in
    /// that volume**, so the response is split the way a whole volume is and every chapter it
    /// yields is stored. Fetching a pack and keeping only the one chapter asked for meant a
    /// volume cost one request per chapter and still never showed as cached.
    ///
    /// The chapters are matched to the catalogue by position: the first heading in the pack is
    /// the chapter whose id was requested, and the catalogue lists that volume's chapters in
    /// the same order.
    private func restrictedChapter(aid: Int, cid: Int) async throws -> ChapterContent? {
        let volumes = await offline.cachedVolumes(for: aid) ?? []

        // The pack is addressed by the volume's own id, which the catalogue row carries. An
        // illustration chapter has no pack of its own — the volume download stops before it —
        // so asking for it by chapter id returned nothing, and opening the illustration first
        // left the whole volume unfilled.
        guard let volume = volumes.first(where: { $0.chapters.contains(where: { $0.id == cid }) }),
              let vid = Int(volume.id) else {
            // No catalogue: the chapter id is all there is, so use it.
            guard let text = try await chapterPack(aid: aid, cid: cid) else { return nil }
            guard let single = TextPackParser.singleChapter(text) else { return nil }
            let content = ChapterContent(
                novelID: aid, chapterID: cid, title: single.title,
                blocks: single.paragraphs.map { ChapterContent.Block.paragraph($0) }
            )
            await offline.saveChapter(content, for: aid)
            return content
        }

        guard let text = try await chapterPack(aid: aid, cid: vid) else { return nil }

        // The pack was addressed by the volume's id, so it begins at the volume's first
        // chapter — regardless of which chapter was asked for.
        guard volume.chapters.contains(where: { $0.id == cid }) else { return nil }
        let start = 0

        let parsed = TextPackParser.parse(text, volumeName: volume.title)
        let chapters = parsed?.chapters ?? []
        var requested: ChapterContent?
        for (offset, chapter) in chapters.enumerated() {
            let target = start + offset
            guard target < volume.chapters.count else { break }
            let link = volume.chapters[target]
            let content: ChapterContent
            if isIllustrationEntry(link.title), chapter.paragraphs.isEmpty {
                // The pack carries no pictures, so this chapter's blocks come from the
                // illustration service. Its addresses are stored now and its bytes are
                // fetched afterwards: a volume download should not wait on two dozen pictures,
                // each of which may take a second. Until the bytes arrive the chapter does not
                // count as stored.
                if let images = try? await illustrationServiceImages(aid: aid, cid: link.id),
                   !images.isEmpty {
                    content = ChapterContent(
                        novelID: aid,
                        chapterID: link.id,
                        title: link.title,
                        blocks: images.map { .image($0) }
                    )
                } else {
                    // The service could not answer: leave it unstored rather than caching a
                    // blank page, so opening it retries.
                    continue
                }
            } else {
                content = ChapterContent(
                    novelID: aid,
                    chapterID: link.id,
                    title: chapter.title,
                    blocks: chapter.paragraphs.map { ChapterContent.Block.paragraph($0) }
                )
            }
            let awaitingPictures = content.blocks.contains { block in
                if case .image = block { return true }
                return false
            }
            await offline.saveChapter(content, for: aid, awaitingPictures: awaitingPictures)
            if awaitingPictures {
                // The text is stored; the pictures are fetched behind it. A volume must not
                // wait on them — two dozen pictures at a second each would hold up the whole
                // download — and the chapter stays marked pending until they land.
                schedulePictureFetch(aid: aid, cid: link.id, blocks: content.blocks)
            }
            if link.id == cid { requested = content }
        }
        return requested
    }

    /// The raw text of one chapter, fetched by its id.
    private func chapterPack(aid: Int, cid: Int) async throws -> String? {
        let data = try await fetchTextPackData(aid: aid, vid: cid)
        guard data.count > 500 else { return nil }
        return TextDecoding.decode(data)
    }



    public func chapter(aid: Int, cid: Int) async throws -> ChapterContent {
        // A downloaded chapter always wins, which is what makes offline reading
        // work at all.
        if let cached = await offline.chapter(aid, cid: cid) {
            // A chapter whose pictures were never fetched still needs the network to display,
            // so it counts as stored only when every one of them is on disk. The check reads
            // the file system directly: asking the store once per picture meant one actor hop
            // each, and an illustration chapter has two dozen.
            var matches = picturesAreStored(cached, aid: aid)
            if matches {
                let title = await catalogueTitle(aid: aid, cid: cid)
                if let title { matches = cached.title == title }
            }
            // An empty chapter of a delisted book came from a build that stored the pack's
            // illustration placeholder; it holds nothing, so it is not an answer.
            var emptyForDelisted = false
            if cached.blocks.isEmpty {
                emptyForDelisted = await isDelistedBook(aid: aid)
            }
            if matches, !emptyForDelisted { return cached }

            // The chapter itself is fine; only its pictures are missing — a copy stored by a
            // download that was interrupted before they arrived.
            //
            // The addresses are returned at once and the pictures fill in behind, rather than
            // fetched here: a page of two dozen illustrations took long enough that the reader
            // sat on a spinner the whole time, and a cancelled task left the chapter looking
            // cached with nothing on disk. The chapter is marked pending so no screen claims it
            // is complete until the bytes are there.
            let titleMatches = await cacheMatchesCatalogue(cached, aid: aid, cid: cid)
            if !cached.blocks.isEmpty, !matches, titleMatches {
                await offline.saveChapter(cached, for: aid, awaitingPictures: true)
                schedulePictureFetch(aid: aid, cid: cid, blocks: cached.blocks)
                return cached
            }
        }
        // The pack path is for delisted books only. Trying it first for everyone cost an
        // extra request per chapter, and — worse — when it happened to succeed the WAP path
        // was skipped, which is how a book's illustrations disappeared: the pack carries no
        // image links.
        if await isDelistedBook(aid: aid) {
            // Fast path: if this chapter is in the bundled restricted-illustration index,
            // resolve it immediately in 0ms without waiting on a whole-volume `packtxt.php`
            // download that carries no pictures anyway.
            if let images = IllustrationService.bundledImages(aid: aid, cid: cid),
               !images.isEmpty {
                let content = ChapterContent(
                    novelID: aid,
                    chapterID: cid,
                    title: await illustrationTitle(aid: aid, cid: cid) ?? "插图",
                    blocks: images.map { .image($0) }
                )
                await offline.saveChapter(content, for: aid, awaitingPictures: true)
                schedulePictureFetch(aid: aid, cid: cid, blocks: content.blocks)
                return content
            }
            // No second save: `restrictedChapter` stores the whole volume itself, and it marks an
            // illustration chapter pending until its pictures land. Storing the returned chapter
            // again here wrote it as complete — overriding that mark a moment after it was set,
            // so the row showed "not stored" until the pictures arrived by another route.
            if let restricted = try? await restrictedChapter(aid: aid, cid: cid) {
                return restricted
            }
            // Fallback for any illustration chapter resolved via an optional override service.
            if let images = try? await illustrationServiceImages(aid: aid, cid: cid),
               !images.isEmpty {
                let content = ChapterContent(
                    novelID: aid,
                    chapterID: cid,
                    title: await illustrationTitle(aid: aid, cid: cid) ?? "插图",
                    blocks: images.map { .image($0) }
                )
                // Same treatment as the volume pass: store the addresses, mark the chapter
                // pending, and fetch the pictures behind it.
                await offline.saveChapter(content, for: aid, awaitingPictures: true)
                schedulePictureFetch(aid: aid, cid: cid, blocks: content.blocks)
                return content
            }
            throw Wenku8Error.unavailable("这一章暂时无法获取，请稍后重试。")
        }
        var pages: [ChapterContent] = []
        var page = 1
        var total = 1
        repeat {
            let html = try await client.wap("/article/readchapter.php?aid=\(aid)&cid=\(cid)&page=\(page)&psize=50000")
            if WAPParser.requiresLogin(html) {
                throw Wenku8Error.needLogin
            }
            let parsed = WAPParser.chapterContent(html, aid: aid, cid: cid)
            (page, total) = WAPParser.pagination(html)
            var merged = parsed
            merged.pageCount = total
            pages.append(merged)
            page += 1
            if page > 100 { break }
        } while page <= total

        let blocks = pages.flatMap(\.blocks)
        let title = pages.first?.title ?? ""
        // The mobile endpoint answers an illustration chapter with a one-line placeholder
        // instead of the pictures, so its presence — not an empty result — is what marks a
        // chapter whose images have to come from the desktop page.
        // The mobile page answers these with the site's own sentence, which differs in
        // wording from page to page (「请在」 vs 「请访问」), so the marker is the phrase they
        // share rather than the whole sentence.
        let illustrationMarkers = ["纯图片内容", "转跳主站看图", "电脑版网页浏览插图"]
        let isIllustrationOnly = blocks.isEmpty || blocks.contains { block in
            guard case .paragraph(let text) = block else { return false }
            return illustrationMarkers.contains { text.contains($0) }
        }
        if isIllustrationOnly {
            let group = max(0, aid / 1000)
            let desktopHTML = try? await client.desktop("/novel/\(group)/\(aid)/\(cid).htm")
            if let desktopHTML {
                let images = DesktopParser.chapterImages(desktopHTML)
                if !images.isEmpty {
                    return ChapterContent(
                        novelID: aid,
                        chapterID: cid,
                        title: title,
                        blocks: images.map { .image($0) }
                    )
                }
                if let reason = desktopChapterNotice(from: desktopHTML), !reason.isEmpty {
                    throw Wenku8Error.unavailable(reason)
                }
            }
            throw Wenku8Error.unavailable("该章节没有可显示的正文")
        }
        return ChapterContent(novelID: aid, chapterID: cid, title: title, blocks: blocks)
    }

    /// Illustration addresses for a chapter the site no longer serves.
    ///
    /// Consults the bundled restricted-illustration index first (zero network, instant lookup),
    /// falling back to `WENKU8_ILLUSTRATION_SERVICE` only when explicitly configured.
    private func illustrationServiceImages(aid: Int, cid: Int) async throws -> [URL]? {
        if let bundled = IllustrationService.bundledImages(aid: aid, cid: cid) {
            return bundled
        }
        guard let base = IllustrationService.baseURL else { return nil }
        var components = URLComponents(url: base.appendingPathComponent("illust"),
                                       resolvingAgainstBaseURL: false)
        // The compact reply: picture ids only. The address is built here, because the host
        // lays pictures out by book group, book, chapter and picture — all of which this side
        // already knows, and repeating them in the reply would only cost bandwidth.
        components?.queryItems = [
            URLQueryItem(name: "aid", value: String(aid)),
            URLQueryItem(name: "cid", value: String(cid)),
        ]
        guard let url = components?.url else { return nil }
        let response = try await client.get(url, timeout: 20)
        guard response.status == 200,
              let payload = try? JSONDecoder().decode(IllustrationReply.self, from: response.data)
        else { return nil }
        return payload.pids.compactMap { IllustrationURL.address(aid: aid, cid: cid, pid: $0) }
    }

    /// Fetches a stored chapter's pictures, deduplicated per `(aid, cid)`, then marks it stored.
    private func schedulePictureFetch(aid: Int, cid: Int, blocks: [ChapterContent.Block]) {
        let urls: [URL] = blocks.compactMap { block in
            if case .image(let url) = block { return url }
            return nil
        }
        guard !urls.isEmpty else { return }
        let client = self.client
        let offline = self.offline
        Task.detached(priority: .utility) {
            guard await PictureFetchRegistry.shared.begin(aid: aid, cid: cid) else { return }
            defer { Task { await PictureFetchRegistry.shared.end(aid: aid, cid: cid) } }
            var complete = true
            for url in urls {
                guard await offline.entry(for: aid) != nil else { return }
                if offline.storedImageURLSync(for: aid, remote: url) != nil { continue }
                if let data = try? await client.imageData(url) {
                    await offline.saveImage(data, for: aid, remote: url)
                } else {
                    complete = false
                }
            }
            if complete {
                await offline.markPicturesStored(for: aid, cid: cid)
            }
        }
    }

    /// Whether a chapter is an illustration by its catalogue title.
    private func isIllustrationEntry(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        return trimmed == "插图" || trimmed == "彩页" || trimmed.hasSuffix("插图")
    }

    /// The catalogue's title for a chapter, so the reader's heading matches the list.
    private func illustrationTitle(aid: Int, cid: Int) async -> String? {
        guard let volumes = await offline.cachedVolumes(for: aid) else { return nil }
        return volumes.flatMap(\.chapters).first { $0.id == cid }?.title
    }

    /// Extracts the site's own notice from a desktop chapter page when the body was replaced.
    private func desktopChapterNotice(from html: String) -> String? {
        if DesktopParser.isPlaceholder(html) { return nil }
        let text = Markup.plainText(html)
        for marker in ["因版权问题", "不再提供该小说的阅读", "该文章不存在", "本章节是纯图片内容"] {
            guard let range = text.range(of: marker) else { continue }
            // Keep the sentence the marker sits in, so the user sees the site's
            // wording rather than a bare fragment.
            let tail = text[range.lowerBound...]
            let sentence = tail.prefix { !"。！\n".contains($0) }
            let notice = Markup.normalize(String(sentence))
            if !notice.isEmpty { return notice + "。" }
        }
        return nil
    }

}
