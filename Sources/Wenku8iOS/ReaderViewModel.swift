import SwiftUI
import Wenku8Core

@MainActor
final class ReaderViewModel: ObservableObject {
    @Published private(set) var chapters: [ChapterLink]
    @Published var index: Int
    @Published private(set) var content: ChapterContent?
    @Published private(set) var isLoading = false
    @Published private(set) var error: Error?

    let novelID: Int
    private let service: NovelService
    private var cache: [Int: ChapterContent] = [:]
    private var loadToken = UUID()

    init(novelID: Int, chapters: [ChapterLink], startIndex: Int, service: NovelService = NovelService()) {
        self.novelID = novelID
        self.chapters = chapters
        self.index = min(max(0, startIndex), max(0, chapters.count - 1))
        self.service = service
    }

    var current: ChapterLink? {
        guard chapters.indices.contains(index) else { return nil }
        return chapters[index]
    }

    var canGoPrevious: Bool { index > 0 }
    var canGoNext: Bool { index + 1 < chapters.count }

    func load() async {
        guard let chapter = current else { return }
        if let cached = cache[chapter.id] {
            content = cached
            error = nil
            return
        }
        let token = UUID()
        loadToken = token
        if content?.chapterID != chapter.id {
            content = nil
        }
        isLoading = true
        error = nil
        defer { if loadToken == token { isLoading = false } }
        do {
            let result = try await service.chapter(aid: novelID, cid: chapter.id)
            cache[chapter.id] = result
            guard loadToken == token else { return }
            content = result
        } catch {
            guard loadToken == token else { return }
            self.error = error
        }
    }

    func goPrevious() async {
        guard canGoPrevious else { return }
        index -= 1
        await load()
    }

    func goNext() async {
        guard canGoNext else { return }
        index += 1
        await load()
    }

    func jump(to newIndex: Int) async {
        guard chapters.indices.contains(newIndex) else { return }
        index = newIndex
        await load()
    }

    /// Downloaded copy of an illustration, if any. The lookup is asynchronous, so
    /// results are memoised and a background refresh republishes the view.
    private var localImages: [String: URL] = [:]

    func localImageURL(for remote: URL) -> URL? {
        let key = remote.absoluteString
        if let cached = localImages[key] { return cached }
        return OfflineStore.shared.storedImageURLSync(for: novelID, remote: remote)
    }

    /// Warms the cache for a neighbouring chapter so a page swipe does not show
    /// an empty page while the request is in flight.
    func prefetch(_ newIndex: Int) async {
        guard chapters.indices.contains(newIndex) else { return }
        let chapter = chapters[newIndex]
        guard cache[chapter.id] == nil else { return }
        guard let result = try? await service.chapter(aid: novelID, cid: chapter.id) else { return }
        cache[chapter.id] = result
    }
}

struct ReaderTheme: Equatable {
    var background: Color
    var text: Color

    static let paper = ReaderTheme(
        background: Color(red: 0.98, green: 0.96, blue: 0.91),
        text: Color(red: 0.16, green: 0.14, blue: 0.12)
    )
    static let sepia = ReaderTheme(
        background: Color(red: 0.93, green: 0.88, blue: 0.78),
        text: Color(red: 0.22, green: 0.18, blue: 0.12)
    )
    /// 纸白 with the lights off: same warmth, dark enough not to glare.
    static let paperDark = ReaderTheme(
        background: Color(red: 0.13, green: 0.12, blue: 0.10),
        text: Color(red: 0.80, green: 0.78, blue: 0.74)
    )
    /// 护眼 with the lights off: keeps the amber tint.
    static let sepiaDark = ReaderTheme(
        background: Color(red: 0.16, green: 0.14, blue: 0.10),
        text: Color(red: 0.85, green: 0.80, blue: 0.70)
    )
    static let night = ReaderTheme(
        background: Color(red: 0.07, green: 0.07, blue: 0.09),
        text: Color(red: 0.82, green: 0.82, blue: 0.85)
    )
    static let system = ReaderTheme(
        background: Color(uiColor: .systemBackground),
        text: Color(uiColor: .label)
    )

    static let all: [(name: String, theme: ReaderTheme)] = [
        ("纸白", .paper),
        ("护眼", .sepia),
        ("夜间", .night),
        ("跟随系统", .system),
    ]
}

