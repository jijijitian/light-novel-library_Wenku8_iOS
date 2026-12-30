import SwiftUI
import Wenku8Core

/// Every book with a recorded reading position, most recently read first.
///
/// It used to sit at the bottom of the shelf, where it competed with the shelf itself — the
/// list of books someone keeps is not the same list as the ones they are partway through. It is
/// reached from 我的 instead, which is where the rest of the reader's own state lives.
struct ReadingProgressView: View {
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var store: LibraryStore
    @State private var offlineNovels: [Int: NovelSummary] = [:]

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.unitsStyle = .short
        return formatter
    }()

    private var novels: [NovelSummary] {
        var lookup: [Int: NovelSummary] = offlineNovels
        for novel in store.saved { lookup[novel.id] = novel }
        for entry in account.remoteShelf { lookup[entry.novel.id] = entry.novel }
        return store.progress.values
            .sorted { $0.updated > $1.updated }
            .map { prog in
                lookup[prog.novelID] ?? NovelSummary(
                    id: prog.novelID,
                    title: "作品 #\(prog.novelID)",
                    coverURL: CoverURL.image(for: prog.novelID)
                )
            }
    }

    var body: some View {
        ScrollView {
            if novels.isEmpty {
                EmptyStateView(
                    symbol: "timer",
                    title: "还没有阅读记录",
                    message: "打开一本书开始阅读，进度会记录在这里。"
                )
                .padding(.top, 40)
            } else {
                VStack(spacing: 10) {
                    ForEach(novels) { novel in
                        row(novel)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 30)
            }
        }
        .background { AppBackground() }
        .navigationTitle("阅读进度")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            let entries = await OfflineStore.shared.entries()
            var map: [Int: NovelSummary] = [:]
            for entry in entries {
                map[entry.novelID] = NovelSummary(
                    id: entry.novelID,
                    title: entry.title,
                    author: entry.author,
                    coverURL: entry.detail?.coverURL ?? CoverURL.image(for: entry.novelID)
                )
            }
            offlineNovels = map
        }
    }

    private func row(_ novel: NovelSummary) -> some View {
        Button {
            router.open(.novel(novel.id))
        } label: {
            HStack(spacing: 12) {
                CoverCard(url: novel.coverURL, title: novel.title, width: 44, height: 62)
                VStack(alignment: .leading, spacing: 3) {
                    Text(novel.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if let progress = store.progress(for: novel.id) {
                        Text(progress.chapterTitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Text(Self.relativeFormatter.localizedString(for: progress.updated, relativeTo: Date()))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
            }
            .padding(14)
            .glassCard(cornerRadius: 20)
        }
        .buttonStyle(.plain)
    }
}
