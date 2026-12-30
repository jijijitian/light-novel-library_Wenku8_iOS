import Foundation
#if canImport(FoundationNetworking)
// The parser tests compile this module on Linux, where `URLRequest` and `URLSession`
// live in a separate module. Only the image download needs them.
import FoundationNetworking
#endif

public struct SearchQuery: Hashable, Sendable {
    public enum Field: String, CaseIterable, Identifiable, Sendable {
        case title
        case author

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .title: return "书名"
            case .author: return "作者"
            }
        }

        var parameter: String { rawValue == "title" ? "articlename" : "author" }
    }

    public var keyword: String
    public var field: Field

    public init(keyword: String, field: Field = .title) {
        self.keyword = keyword
        self.field = field
    }
}

/// Keeps concurrent metadata fetches for the same book from running twice.
///
/// More than one caller asks for a book's catalogue at launch — the shelf's own refresh and
/// its metadata pass both walk the shelf — and on the website path a catalogue costs one
/// request per page. Without this, every launch downloaded each missing book's catalogue
/// twice over.
actor MetadataFetchRegistry {
    static let shared = MetadataFetchRegistry()

    private var inFlight: Set<Int> = []

    /// Returns true when the caller is the one that should do the work.
    func begin(_ aid: Int) -> Bool {
        inFlight.insert(aid).inserted
    }

    func end(_ aid: Int) {
        inFlight.remove(aid)
    }
}

/// Deduplicates background illustration downloads per `(aid, cid)` chapter.
actor PictureFetchRegistry {
    static let shared = PictureFetchRegistry()

    private var inFlight: Set<String> = []

    func begin(aid: Int, cid: Int) -> Bool {
        inFlight.insert("\(aid):\(cid)").inserted
    }

    func end(aid: Int, cid: Int) {
        inFlight.remove("\(aid):\(cid)")
    }
}

public struct NovelService: Sendable {
    let client: Wenku8Client
    /// Local download cache consulted before the network.
    let offline: OfflineStore

    public init(
        client: Wenku8Client = .shared,
        offline: OfflineStore = .shared
    ) {
        self.client = client
        self.offline = offline
    }


    public struct Connectivity: Sendable, Equatable {
        public var isReachable: Bool
        /// Round trip in seconds, when a request completed.
        public var latency: TimeInterval?
        /// One short line: what answered, or why it did not.
        public var detail: String
    }

    /// Requests the site's mobile home page and reports how long it took.
    public func checkSiteConnectivity() async -> Connectivity {
        let started = Date()
        do {
            let html = try await client.wap("/")
            let elapsed = Date().timeIntervalSince(started)
            guard !html.isEmpty else {
                return Connectivity( isReachable: false, latency: nil,
                                    detail: "站点返回了空页面")
            }
            return Connectivity( isReachable: true, latency: elapsed,
                                detail: "已连接 \(SiteDomain.current.title)")
        } catch {
            return Connectivity( isReachable: false, latency: nil,
                                detail: (error as? LocalizedError)?.errorDescription
                                    ?? error.localizedDescription)
        }
    }
}
