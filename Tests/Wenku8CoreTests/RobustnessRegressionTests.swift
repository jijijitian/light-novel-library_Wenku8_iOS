import XCTest
@testable import Wenku8Core

final class RobustnessRegressionTests: XCTestCase {
    private func fixture(_ name: String) throws -> String {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: nil)
                ?? Bundle.module.url(forResource: name, withExtension: nil),
            "missing fixture \(name)"
        )
        return TextDecoding.decode(try Data(contentsOf: url))
    }

    func testLegacyNovelDetailWithoutIsRestrictedDecodes() throws {
        // Manifests written before `isRestricted` existed must still decode cleanly.
        let json = """
        {
          "id": 1614,
          "title": "青春猪头少年",
          "author": "鸭志田一",
          "category": "电击文库",
          "status": "连载中",
          "wordCount": "100万字",
          "updatedAt": "2026-01-01",
          "intro": "简介",
          "recommendations": []
        }
        """
        let detail = try JSONDecoder().decode(NovelDetail.self, from: Data(json.utf8))
        XCTAssertEqual(detail.id, 1614)
        XCTAssertEqual(detail.title, "青春猪头少年")
        XCTAssertFalse(detail.isRestricted)
    }

    func testWAPChapterContentParsesPageTwo() throws {
        let html = try fixture("readchapter-page2.wml")
        let content = WAPParser.chapterContent(html, aid: 1, cid: 1)
        XCTAssertFalse(content.blocks.isEmpty, "page 2+ chapters must not truncate to empty")
    }

    func testWAPNovelDetailParsesLatestChapterTitle() throws {
        let html = try fixture("articleinfo.wml")
        let detail = WAPParser.novelDetail(html, aid: 1)
        let latest = try XCTUnwrap(detail.latestChapter)
        XCTAssertFalse(latest.title.isEmpty, "latestChapter.title must not be empty")
    }

    func testDesktopBookcaseBidDoesNotPrefixCollide() {
        let html = """
        <table>
        <tr>
          <td><input type="checkbox" name="checkid[]" value="999"></td>
          <td><a href="readbookcase.php?aid=1234&amp;bid=999">长书</a></td>
        </tr>
        <tr>
          <td><input type="checkbox" name="checkid[]" value="120"></td>
          <td><a href="readbookcase.php?aid=12&amp;bid=120">短书</a></td>
        </tr>
        </table>
        """
        XCTAssertEqual(DesktopParser.bookcaseBid(forAid: 12, in: html), 120)
        XCTAssertEqual(DesktopParser.bookcaseBid(forAid: 1234, in: html), 999)
    }

    func testDesktopVolumesHandlesReorderedVidAndLongChapterTitles() {
        let longTitle = String(repeating: "很长的章节标题", count: 15)
        let html = """
        <table>
        <tr><td vid="54755" class="vcss" colspan="4">第一卷</td></tr>
        <tr><td class="ccss"><a href="54756.htm">\(longTitle)</a></td></tr>
        <tr><td class="vcss" colspan="4">无编号卷</td></tr>
        <tr><td class="ccss"><a href="54757.htm">短章</a></td></tr>
        </table>
        """
        let volumes = DesktopParser.volumes(html)
        XCTAssertEqual(volumes.count, 2)
        XCTAssertEqual(volumes[0].id, "54755")
        XCTAssertEqual(volumes[0].chapters.first?.title, longTitle)
        XCTAssertEqual(volumes[1].title, "无编号卷")
        XCTAssertEqual(volumes[1].chapters.first?.id, 54757)
    }

    func testDecodeGBKPreservesASCIIDelimiterAfterInvalidLeadByte() {
        // 0x81 followed by '<' (0x3C, invalid GBK trail < 0x40) must NOT swallow '<'.
        let bytes: [UInt8] = [0x81, 0x3C, 0x61, 0x3E] // <invalid><a>
        let decoded = TextDecoding.decodeGBK(Data(bytes))
        XCTAssertTrue(decoded.hasSuffix("<a>"), "got: \(decoded)")
    }

    func testLooksLikeImageRejectsHTMLAndAcceptsImageHeaders() {
        XCTAssertFalse(Wenku8Client.looksLikeImage(Data("<html>403 Forbidden</html>".utf8), mimeType: "text/html"))
        XCTAssertFalse(Wenku8Client.looksLikeImage(Data("<html>not found</html>".utf8), mimeType: nil))
        XCTAssertTrue(Wenku8Client.looksLikeImage(Data([0xFF, 0xD8, 0xFF, 0xE0]), mimeType: nil))
        XCTAssertTrue(Wenku8Client.looksLikeImage(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]), mimeType: nil))
        XCTAssertTrue(Wenku8Client.looksLikeImage(Data([0x47, 0x49, 0x46, 0x38, 0x39, 0x61]), mimeType: nil))
    }

    func testOfflineStoreMakeEntryPreservesPendingPicturesAndReviews() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wk8-regression-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = OfflineStore(root: root)

        let detail = NovelDetail(id: 1614, title: "青春猪头少年", author: "鸭志田一", isRestricted: true)
        let vol = Volume(id: "54755", title: "第一卷", chapters: [
            ChapterLink(id: 54756, title: "第一章"),
            ChapterLink(id: 54785, title: "插图"),
        ])
        await store.cacheMetadata(detail, coverFile: nil)
        await store.cacheVolumes([vol], for: 1614)

        // Book with cached volumes but 0 downloaded chapters must still appear in metadataOnlyEntries.
        let metaOnly = await store.metadataOnlyEntries()
        XCTAssertEqual(metaOnly.map(\.novelID), [1614])

        // Store pending illustration chapter and reviews.
        let imgURL = URL(string: "https://pic.777743.xyz/1/1614/54785/67547.jpg")!
        let illus = ChapterContent(novelID: 1614, chapterID: 54785, title: "插图", blocks: [.image(imgURL)])
        await store.saveChapter(illus, for: 1614, awaitingPictures: true)
        await store.saveImage(Data([0xFF, 0xD8, 0xFF, 0xE0]), for: 1614, remote: imgURL)
        let review = NovelReview(id: 1, topic: "好书", author: "读者", date: "2026-01-01", replyCount: 0)
        await store.cacheReviews([review], for: 1614, page: 1, totalPages: 3)

        // makeEntry must preserve pendingPictureIDs and reviews instead of wiping them.
        let rebuilt = await store.makeEntry(detail: detail, volumes: [vol], coverFile: nil)
        XCTAssertEqual(rebuilt.pendingPictureIDs, [54785])
        XCTAssertEqual(rebuilt.reviews?.count, 1)
        XCTAssertEqual(rebuilt.reviewsTotalPages, 3)

        await store.saveManifest(rebuilt)
        await store.markPicturesStored(for: 1614, cid: 54785)
        let afterMark = await store.entry(for: 1614)
        XCTAssertTrue(afterMark?.storedChapterIDs.contains(54785) == true)
        XCTAssertTrue((afterMark?.pendingPictureIDs ?? []).isEmpty)

        // Deleting chapter prunes unused images too.
        _ = await store.deleteChapters([54785], for: 1614)
        XCTAssertNil(store.storedImageURLSync(for: 1614, remote: imgURL))
    }

    func testBundledRestrictedIllustrationsResolveLocallyWithoutServer() {
        XCTAssertNil(IllustrationService.baseURL)
        XCTAssertGreaterThanOrEqual(IllustrationService.bundledChapterCount, 1114)

        // Standard .jpg chapter (aid=1614, cid=54785)
        let jpgs = IllustrationService.bundledImages(aid: 1614, cid: 54785)
        XCTAssertEqual(jpgs?.count, 13)
        XCTAssertEqual(jpgs?.first?.absoluteString, "https://pic.777743.xyz/1/1614/54785/67547.jpg")

        // Previously missed .gif chapter (aid=12, cid=27349)
        let gifs = IllustrationService.bundledImages(aid: 12, cid: 27349)
        XCTAssertNotNil(gifs)
        XCTAssertTrue(gifs?.contains { $0.absoluteString == "https://pic.777743.xyz/0/12/27349/30689.gif" } == true)

        // Mixed .png + .jpg chapter (aid=8, cid=27191)
        let mixed = IllustrationService.bundledImages(aid: 8, cid: 27191)
        XCTAssertNotNil(mixed)
        XCTAssertTrue(mixed?.contains { $0.absoluteString.hasSuffix(".png") } == true)
        XCTAssertTrue(mixed?.contains { $0.absoluteString.hasSuffix(".jpg") } == true)

        // Unknown chapter returns nil cleanly
        XCTAssertNil(IllustrationService.bundledImages(aid: 999999, cid: 999999))
    }
}
