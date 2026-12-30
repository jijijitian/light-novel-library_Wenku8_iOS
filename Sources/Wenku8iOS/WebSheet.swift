import SwiftUI
import SafariServices
import Wenku8Core

struct WebSheet: UIViewControllerRepresentable {
    var url: URL?

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let configuration = SFSafariViewController.Configuration()
        configuration.entersReaderIfAvailable = false
        let fallback = SiteDomain.current.webURL("/")
        let safeURL: URL
        if let candidate = url,
           let scheme = candidate.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            safeURL = candidate
        } else {
            safeURL = fallback
        }
        let controller = SFSafariViewController(
            url: safeURL,
            configuration: configuration
        )
        controller.preferredControlTintColor = UIColor(AppTheme.accent)
        return controller
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}

struct WebSheetItem: Identifiable {
    var id = UUID()
    var url: URL?
}
