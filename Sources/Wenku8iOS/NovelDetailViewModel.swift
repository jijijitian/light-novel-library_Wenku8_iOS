import SwiftUI
import Wenku8Core

@MainActor
final class NovelDetailViewModel: ObservableObject {
    @Published private(set) var detail: NovelDetail?
    @Published private(set) var volumes: [Volume] = []
    @Published private(set) var isLoading = false
    @Published private(set) var isLoadingVolumes = false
    @Published private(set) var error: Error?
    /// Why the catalogue could not be loaded, shown on the page instead of being swallowed.
    @Published private(set) var volumesError: Error?

    private let service: NovelService
    private var loaded = false
    /// Identifies the current load, so a superseded one cannot write over its result.
    private var generation = 0

    init(service: NovelService = NovelService()) {
        self.service = service
    }

    /// Loads a book's page.
    ///
    /// Cached metadata is the whole story on a normal visit: the page renders from it and
    /// the network is left alone. Refreshing behind the reader's back changed the page
    /// under them for no request they made. A book with nothing cached fetches once, and
    /// after that only an explicit pull-to-refresh reaches the network.
    func load(novelID: Int, force: Bool = false) async {
        guard force || !loaded else { return }
        // A forced refresh supersedes a load already in flight instead of being dropped by
        // it. It used to return here, so a pull while the first load was still running did
        // nothing at all — the spinner turned and the page stayed empty.
        if isLoading && !force { return }

        generation &+= 1
        let mine = generation
        isLoading = true
        defer { if generation == mine { isLoading = false } }

        if !force, let cached = await service.cachedDetail(aid: novelID) {
            // Book and catalogue both come from the cache: the catalogue is part of the
            // metadata now, so a book opened once is complete offline.
            guard generation == mine else { return }
            detail = cached
            // A cached book whose cover was never stored still points at the remote image;
            // store it in the background so the next visit is fully offline.
            Task { await service.ensureCachedCover(aid: novelID) }
            let stored = await service.cachedVolumes(aid: novelID) ?? []
            if !stored.isEmpty {
                volumes = stored
                loaded = true
                isLoadingVolumes = false
                return
            }
            // The book is known but its catalogue was never stored — every shelf book
            // cached before catalogues were saved. Show the book at once and fetch the
            // catalogue behind it, instead of returning a page with no chapters and
            // waiting for the reader to guess that a refresh would help.
            loaded = true
            isLoadingVolumes = true
            do {
                let fetched = try await service.fetchVolumes(aid: novelID)
                if generation == mine {
                    volumes = fetched
                    volumesError = nil
                }
            } catch {
                if generation == mine { volumesError = error }
            }
            if generation == mine { isLoadingVolumes = false }
            return
        }

        async let detailTask = service.fetchDetail(aid: novelID)
        async let volumesTask = service.fetchVolumes(aid: novelID)
        do {
            let fetched = try await detailTask
            if generation == mine {
                detail = fetched
                error = nil
                loaded = true
            }
        } catch {
            if generation == mine, detail == nil { self.error = error }
        }
        do {
            let result = try await volumesTask
            if generation == mine {
                volumes = result
                volumesError = nil
            }
        } catch {
            if generation == mine { volumesError = error }
        }
        if generation == mine { isLoadingVolumes = false }
    }

    /// A user-initiated refresh: re-reads the book from the service.
    /// Minimum time the refresh indicator stays up, matching the home screen.
    private static let minimumRefreshDuration: Duration = .milliseconds(1200)

    func refresh(novelID: Int) async {
        // Same floor as the home screen: a warm refresh otherwise finishes in a few
        // hundred milliseconds and the spinner retracts before it registers, which reads
        // as "the pull did nothing". Polled rather than a single sleep, because a
        // cancelled sleep returns immediately.
        // Outside this task's cancellation: `.refreshable` cancels its closure when the
        // control retracts, and a cancelled task cannot finish a fetch. An unstructured
        // task does not inherit that cancellation.
        let started = ContinuousClock.now
        loaded = false
        let work = Task { await self.load(novelID: novelID, force: true) }
        await work.value
        let deadline = started + Self.minimumRefreshDuration
        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }
}

