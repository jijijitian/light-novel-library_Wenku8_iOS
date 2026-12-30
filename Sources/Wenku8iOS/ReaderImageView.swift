import SwiftUI
import Wenku8Core

// MARK: - Images

struct ZoomedImage: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

/// Inline illustration. The site serves full-resolution scans (over 5000px
/// wide), so they are downsampled by the image loader and opened at full size in
/// `ImageViewer` when tapped.
struct ReaderImage: View {
    var url: URL
    var theme: ReaderTheme
    /// Set when the illustration was downloaded, so it renders without a network.
    var localURL: URL?

    @State private var failed = false

    /// A downloaded copy always wins over the remote URL.
    private var resolved: URL { localURL ?? url }

    var body: some View {
        Group {
            if failed {
                VStack(spacing: 8) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.title2)
                    Text("插图加载失败")
                        .font(.caption)
                }
                .foregroundStyle(theme.text.opacity(0.6))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
            } else {
                AsyncImage(url: resolved, transaction: Transaction(animation: .easeOut(duration: 0.2))) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    case .failure:
                        Color.clear.frame(height: 1).onAppear { failed = true }
                    case .empty:
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(theme.text.opacity(0.08))
                            ProgressView().tint(theme.text)
                        }
                        .frame(height: 220)
                    @unknown default:
                        Color.clear.frame(height: 1)
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .onChange(of: resolved) { _, _ in
            failed = false
        }
    }
}

/// Full-screen, zoomable illustration.
struct ImageViewer: View {
    var url: URL
    var theme: ReaderTheme
    var onClose: () -> Void

    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(scale)
                        .gesture(
                            MagnificationGesture()
                                .onChanged { value in
                                    scale = min(max(lastScale * value, 1), 5)
                                }
                                .onEnded { _ in lastScale = scale }
                        )
                        .onTapGesture(count: 2) {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                scale = scale > 1 ? 1 : 2.5
                                lastScale = scale
                            }
                        }
                case .failure:
                    Text("插图加载失败")
                        .foregroundStyle(.white.opacity(0.7))
                default:
                    ProgressView().tint(.white)
                }
            }

            VStack {
                HStack {
                    Spacer()
                    Button {
                        onClose()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title)
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(.white)
                            .padding()
                    }
                }
                Spacer()
                if scale > 1 {
                    Text("双指缩放，双击还原")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.55))
                        .padding(.bottom, 24)
                }
            }
        }
    }
}
