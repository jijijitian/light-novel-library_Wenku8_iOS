import Foundation

/// Where illustration addresses come from for books the site no longer serves.
///
/// A delisted book keeps its catalogue but loses every reading page, so its illustration
/// chapters have no page to read addresses from. The app bundles a pre-built chapter-to-picture
/// index (`restricted-illustrations.json`, ~157 KB) inside `Wenku8Core` so restricted-book
/// illustrations resolve locally with zero server dependency.
public enum IllustrationService {
    /// Optional external override for local development or testing.
    ///
    /// Returns `nil` by default so production builds never contact an external illustration
    /// server; set `WENKU8_ILLUSTRATION_SERVICE` only when explicitly overriding locally.
    public static var baseURL: URL? {
        if let raw = ProcessInfo.processInfo.environment["WENKU8_ILLUSTRATION_SERVICE"],
           !raw.isEmpty {
            return URL(string: raw)
        }
        return nil
    }

    /// Bundled map of `cid -> [pictureToken]` loaded lazily once from `Wenku8Core` resources.
    private static let bundledIndex: [Int: [String]] = {
        guard let url = CoreResources.bundle.url(
            forResource: "restricted-illustrations",
            withExtension: "json"
        ),
              let data = try? Data(contentsOf: url),
              let raw = try? JSONDecoder().decode([String: [String]].self, from: data)
        else { return [:] }

        var result: [Int: [String]] = [:]
        result.reserveCapacity(raw.count)
        for (key, tokens) in raw {
            if let cid = Int(key), !tokens.isEmpty {
                result[cid] = tokens
            }
        }
        return result
    }()

    /// Total number of illustration chapters bundled in the app.
    public static var bundledChapterCount: Int { bundledIndex.count }

    /// Resolves picture URLs for a chapter from the bundled index, or `nil` when absent.
    public static func bundledImages(aid: Int, cid: Int) -> [URL]? {
        guard let tokens = bundledIndex[cid], !tokens.isEmpty else { return nil }
        let urls = tokens.compactMap { IllustrationURL.address(aid: aid, cid: cid, pid: $0) }
        return urls.isEmpty ? nil : urls
    }
}

/// How an illustration picture's address is laid out.
public enum IllustrationURL {
    /// The picture host. Pictures are served from the same place the website uses.
    public static let host = "https://pic.777743.xyz"

    /// The address of one picture.
    ///
    /// The host arranges them by book group, book, chapter and picture filename:
    /// `<host>/<aid / 1000>/<aid>/<cid>/<pid>.jpg` (or `<pid>` verbatim when it already
    /// carries an explicit extension such as `.png` or `.gif`).
    public static func address(aid: Int, cid: Int, pid: String) -> URL? {
        if pid.hasPrefix("https://") || pid.hasPrefix("http://") {
            return URL(string: pid)
        }
        let filename = pid.contains(".") ? pid : "\(pid).jpg"
        return URL(string: "\(host)/\(aid / 1000)/\(aid)/\(cid)/\(filename)")
    }
}

/// Optional external service reply format when `WENKU8_ILLUSTRATION_SERVICE` is set.
struct IllustrationReply: Decodable {
    var cid: Int
    var aid: Int
    var pids: [String]
}
