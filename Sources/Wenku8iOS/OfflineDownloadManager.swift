import Foundation
import Wenku8Core

/// Drives a book download and exposes its progress to the UI.
///
/// Kept separate from `OfflineStore` (which only touches disk) so the store stays
/// testable without a network, and so the download can be cancelled mid-book and
/// resumed later from whatever chapters already landed.
@MainActor
public final class OfflineDownloadManager: ObservableObject {
    public struct Progress: Equatable {
        public var novelID: Int
        public var completed: Int
        public var total: Int
        /// The book being downloaded. The chapter title changes constantly and identified
        /// nothing to the reader — the progress row showed a chapter name where a book
        /// name was expected.
        public var novelTitle: String
        /// Chapter currently in flight, shown as the detail line.
        public var currentChapterTitle: String
        /// Id of the chapter in flight, so the catalogue can mark that exact row.
        public var currentChapterID: Int?

        public var fraction: Double {
            total > 0 ? Double(completed) / Double(total) : 0
        }
    }

    public static let shared = OfflineDownloadManager()

    @Published public private(set) var progress: Progress?
    @Published public private(set) var lastError: String?

    private let service: NovelService
    private let store: OfflineStore
    private var task: Task<Void, Never>?

    public init(service: NovelService = NovelService(), store: OfflineStore = .shared) {
        self.service = service
        self.store = store
    }

    public var isDownloading: Bool { progress != nil || startingNovelID != nil }

    /// Set the moment a download is requested, before the first request returns.
    ///
    /// The book's detail and catalogue are fetched before any chapter can be counted, and
    /// without this the button flipped back to "继续下载" for that second and then to
    /// "正在下载" again — it read as the tap having failed.
    @Published public private(set) var startingNovelID: Int?

    private var activeDownloadToken: UUID?

    public func isDownloading(_ aid: Int) -> Bool {
        progress?.novelID == aid || startingNovelID == aid
    }

    public func download(novelID aid: Int, volumeIDs: Set<String>? = nil) {
        guard !isDownloading else { return }
        lastError = nil
        let token = UUID()
        activeDownloadToken = token
        // Published immediately so the UI switches on the tap, not on the first response.
        startingNovelID = aid
        task?.cancel()
        task = Task { [weak self] in
            await self?.run(aid: aid, volumeIDs: volumeIDs, token: token)
        }
    }

    /// Reports that a chapter is being fetched outside the download queue.
    ///
    /// A delisted book's pack is fetched the moment a chapter is opened; without this the
    /// downloads page shows nothing while a multi-megabyte volume is on the wire.
    public func noteAutomaticVolumeFetch(novelID: Int, chapterID: Int) {
        guard progress == nil else { return }
        automaticBusyChapterID = chapterID
        // No chapter id here: the downloads page names the volume, and a chapter id would make
        // its row — and the chapter's own tick — report "downloading" for a chapter that is
        // merely being read.
        progress = Progress(
            novelID: novelID,
            completed: 0,
            total: 1,
            novelTitle: Self.automaticVolumeTitle,
            currentChapterTitle: "所在分卷",
            currentChapterID: nil
        )
    }

    /// The chapter whose volume an automatic fetch is running for, if any.
    ///
    /// Kept apart from `progress`, so the downloads page can name it without the catalogue
    /// treating the chapter as a queued download.
    @Published public private(set) var automaticBusyChapterID: Int?

    /// Bumped whenever a stored chapter's state changes outside a queued download.
    ///
    /// Reading a delisted chapter stores a whole volume, and that volume's pictures finish
    /// arriving later still. Neither goes through `progress`, so the catalogue had no reason to
    /// re-read what was stored and kept showing the chapters as uncached.
    @Published public private(set) var catalogueRevision = 0

    /// The volume being fetched right now, for books that are downloaded a volume at a time.
    ///
    /// A delisted book arrives as one pack per volume, so every chapter of that volume is
    /// fetched at once. Naming only the current chapter made the rest look untouched while
    /// they were already on their way.
    @Published public private(set) var downloadingVolumeChapterIDs: Set<Int> = []

    /// Tells the catalogue that what is stored has changed.
    public func noteStorageChanged() {
        catalogueRevision &+= 1
    }

    /// Ends an automatic volume fetch, leaving a short "finished" note behind.
    ///
    /// A volume download takes about two seconds, so clearing the row the moment it lands
    /// left the downloads page showing nothing at all — the work happened, and anybody who
    /// looked a second later would not know it had. The note stays just long enough to be
    /// seen, then clears itself.
    public func finishAutomaticVolumeFetch() {
        guard progress?.total == 1, progress?.novelTitle == Self.automaticVolumeTitle else { return }
        automaticBusyChapterID = nil
        automaticFinish = "已下载分卷"
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            await MainActor.run {
                guard let self else { return }
                self.progress = nil
                self.automaticFinish = nil
                self.automaticBusyChapterID = nil
            }
        }
    }

    /// Shown briefly after an automatic fetch, so the work is visible.
    @Published public private(set) var automaticFinish: String?

    /// Prefix used for rows that describe an automatic fetch rather than a queued download.
    static let automaticVolumeTitle = "正在下载分卷"

    public func cancel() {
        activeDownloadToken = nil
        task?.cancel()
        task = nil
        progress = nil
        startingNovelID = nil
        downloadingVolumeChapterIDs = []
    }

    private func run(aid: Int, volumeIDs: Set<String>?, token: UUID) async {
        defer {
            if activeDownloadToken == token {
                progress = nil
                startingNovelID = nil
                downloadingVolumeChapterIDs = []
                activeDownloadToken = nil
            }
        }
        do {
            let detail = try await service.detail(aid: aid)
            guard activeDownloadToken == token, !Task.isCancelled else { return }
            let allVolumes = try await service.volumes(aid: aid)
            guard activeDownloadToken == token, !Task.isCancelled else { return }
            // A selected subset only limits what is fetched; the manifest keeps the whole
            // catalogue so the reader can still see the rest.
            let selected = volumeIDs.map { ids in
                allVolumes.filter { ids.contains($0.id) }
            } ?? allVolumes
            let chapters = selected.flatMap(\.chapters)
            guard !chapters.isEmpty else {
                lastError = "这本书没有可下载的章节"
                return
            }

            // Cache the cover first: it is what the offline shelf shows.
            var coverFileName: String?
            if let cover = detail.coverURL,
               let data = try? await fetch(cover) {
                coverFileName = await store.saveCover(data, for: aid, remote: cover)
            }
            guard activeDownloadToken == token, !Task.isCancelled else { return }

            var entry = await store.makeEntry(
                detail: detail,
                volumes: allVolumes,
                coverFile: coverFileName
            )
            await store.saveManifest(entry)

            let missing = chapters.filter { !entry.storedChapterIDs.contains($0.id) }
            startingNovelID = nil
            progress = Progress(
                novelID: aid,
                completed: chapters.count - missing.count,
                total: chapters.count,
                novelTitle: detail.title,
                currentChapterTitle: missing.first?.title ?? "",
                currentChapterID: missing.first?.id
            )

            if await service.isRestricted(aid) {
                await downloadDelisted(
                    aid: aid,
                    volumes: selected,
                    chapters: chapters,
                    entry: &entry,
                    token: token
                )
                guard activeDownloadToken == token else { return }
                entry.bytes = await store.usedBytes(for: aid)
                entry.updatedAt = Date()
                await store.saveManifest(entry)
                return
            }

            for chapter in missing {
                if Task.isCancelled || activeDownloadToken != token { break }
                progress?.currentChapterTitle = chapter.title
                progress?.currentChapterID = chapter.id
                var stored = false
                for attempt in 0..<2 where !stored {
                    if Task.isCancelled || activeDownloadToken != token { break }
                    do {
                        let content = try await service.chapter(aid: aid, cid: chapter.id)
                        if Task.isCancelled || activeDownloadToken != token { break }
                        let needsPictures = content.blocks.contains { block in
                            guard case .image(let url) = block else { return false }
                            return store.storedImageURLSync(for: aid, remote: url) == nil
                        }
                        await store.saveChapter(content, for: aid, awaitingPictures: needsPictures)
                        if needsPictures {
                            var complete = true
                            for case let .image(url) in content.blocks {
                                if Task.isCancelled || activeDownloadToken != token {
                                    complete = false
                                    break
                                }
                                if store.storedImageURLSync(for: aid, remote: url) != nil { continue }
                                if let data = try? await fetch(url) {
                                    await store.saveImage(data, for: aid, remote: url)
                                } else {
                                    complete = false
                                }
                            }
                            if complete {
                                await store.markPicturesStored(for: aid, cid: chapter.id)
                            }
                        }
                        if let refreshed = await store.entry(for: aid) {
                            entry = refreshed
                        }
                        stored = true
                    } catch is CancellationError {
                        break
                    } catch {
                        if attempt == 1 {
                            if activeDownloadToken == token {
                                lastError = (error as? LocalizedError)?.errorDescription
                                    ?? error.localizedDescription
                            }
                        } else {
                            try? await Task.sleep(nanoseconds: 400_000_000)
                        }
                    }
                }
                if activeDownloadToken == token {
                    progress?.completed = chapters.filter { entry.storedChapterIDs.contains($0.id) }.count
                }
            }

            guard activeDownloadToken == token else { return }
            entry.bytes = await store.usedBytes(for: aid)
            entry.updatedAt = Date()
            await store.saveManifest(entry)
        } catch is CancellationError {
            return
        } catch {
            if activeDownloadToken == token {
                lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    private func downloadDelisted(
        aid: Int,
        volumes: [Volume],
        chapters: [ChapterLink],
        entry: inout OfflineStore.Entry,
        token: UUID
    ) async {
        for volume in volumes {
            if Task.isCancelled || activeDownloadToken != token { break }
            let pending = volume.chapters.filter { !entry.storedChapterIDs.contains($0.id) }
            guard !pending.isEmpty else { continue }

            progress?.currentChapterTitle = pending[0].title
            progress?.currentChapterID = pending[0].id
            downloadingVolumeChapterIDs = Set(volume.chapters.map(\.id))

            var fetched = false
            for attempt in 0..<2 where !fetched {
                if Task.isCancelled || activeDownloadToken != token { break }
                do {
                    _ = try await service.chapter(aid: aid, cid: pending[0].id)
                    fetched = true
                } catch is CancellationError {
                    break
                } catch {
                    if attempt == 1 {
                        if activeDownloadToken == token {
                            lastError = (error as? LocalizedError)?.errorDescription
                                ?? error.localizedDescription
                        }
                    } else {
                        try? await Task.sleep(nanoseconds: 400_000_000)
                    }
                }
            }
            if activeDownloadToken == token {
                downloadingVolumeChapterIDs = []
            }
            guard fetched, activeDownloadToken == token else { continue }

            if let refreshed = await store.entry(for: aid) { entry = refreshed }
            progress?.completed = chapters.filter { entry.storedChapterIDs.contains($0.id) }.count
        }
    }

    private func fetch(_ url: URL) async throws -> Data {
        try await Wenku8Client.shared.imageData(url, timeout: 30)
    }

    public func delete(_ aid: Int) async {
        if isDownloading(aid) {
            cancel()
        }
        await store.delete(aid)
        noteStorageChanged()
    }
}
