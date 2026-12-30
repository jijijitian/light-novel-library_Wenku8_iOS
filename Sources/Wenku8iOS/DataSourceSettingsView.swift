import SwiftUI
import Wenku8Core

/// Where the app reads from: which of the site's mirrors.
///
/// The mirror is the only choice the app makes about where content comes from, so the
/// screen is a list of the three hosts rather than a form. Each row says what it is and
/// whether it is the one in use; tapping switches immediately and confirms.
struct DataSourceSettingsView: View {
    @EnvironmentObject private var account: AccountStore
    @AppStorage("site.domain") private var domainRaw = SiteDomain.net.rawValue
    @State private var checks: [NovelService.Connectivity] = []
    @State private var isChecking = false
    @State private var showCopyrightList = false
    @State private var sessionNotice: String?
    #if DEBUG
    private static var didRunCopyrightHook = false
    #endif

    private var current: SiteDomain {
        SiteDomain(rawValue: domainRaw) ?? .net
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Panel(title: "镜像（三处指向同一个站点）") {
                    ForEach(SiteDomain.allCases) { domain in
                        Button {
                            select(domain)
                        } label: {
                            row(domain)
                        }
                        .buttonStyle(.plain)
                        if domain != SiteDomain.allCases.last {
                            Divider()
                        }
                    }
                }

                // Asks the selected mirror whether it answers at all, and how quickly.
                // This is the question a reader has when a page stays empty and they do
                // not know whether to change mirror or wait.
                Panel(title: "连接检测") {
                    PanelRow {
                        Label("确认选中的镜像能否访问", systemImage: "antenna.radiowaves.left.and.right")
                            .font(.subheadline)
                        Spacer(minLength: 0)
                        Button {
                            Task { await runCheck() }
                        } label: {
                            if isChecking {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(isChecking)
                    }

                    Divider()

                    if checks.isEmpty {
                        PanelRow(minHeight: 40) {
                            Text("尚未检测")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        }
                    } else {
                        ForEach(Array(checks.enumerated()), id: \.offset) { _, check in
                            connectivityRow(check)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                        }
                    }
                }

                // The site removed a number of books at rights holders' request; a reader
                // who cannot find one of them needs to know that before assuming a fault.
                Panel {
                    Button {
                        showCopyrightList = true
                    } label: {
                        PanelRow {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("版权下架书目")
                                    .font(.subheadline.weight(.medium))
                                Text("站点因版权要求停止提供的作品")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            Chevron()
                        }
                    }
                    .buttonStyle(.plain)
                }

                Label(
                    "某个域名打不开时换一个即可，账号与书架不会受影响。",
                    systemImage: "info.circle"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .padding(.bottom, 30)
        }
        .background { AppBackground() }
        .sheet(isPresented: $showCopyrightList) {
            CopyrightNoticeSheet()
        }
        .alert("登录状态已变更", isPresented: Binding(
            get: { sessionNotice != nil },
            set: { if !$0 { sessionNotice = nil } }
        )) {
            Button("好", role: .cancel) { sessionNotice = nil }
        } message: {
            Text(sessionNotice ?? "")
        }
        .navigationTitle("数据来源")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            #if DEBUG
            // `WENKU8_OPEN_COPYRIGHT=1` opens the notice directly, so its wording can be
            // checked without tapping through.
            if !Self.didRunCopyrightHook,
               ProcessInfo.processInfo.environment["WENKU8_OPEN_COPYRIGHT"] != nil {
                Self.didRunCopyrightHook = true
                showCopyrightList = true
            }
            #endif
        }
    }

    private func connectivityRow(_ check: NovelService.Connectivity) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Circle()
                    .fill(check.isReachable ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text("站点")
                Spacer(minLength: 0)
                if let latency = check.latency {
                    Text(String(format: "%.2f 秒", latency))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                } else {
                    Text(check.isReachable ? "可达" : "不可达")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Text(check.detail)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(2)
        }
        .padding(.vertical, 2)
    }

    private func runCheck() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        checks = [await NovelService().checkSiteConnectivity()]
    }

    private func row(_ domain: SiteDomain) -> some View {
        PanelRow {
            Text(domain.title)
                .font(.subheadline.weight(.medium))

            Spacer(minLength: 0)

            if domain == current {
                Text("使用中")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color.accentColor)
            }
        }
    }

    private func select(_ domain: SiteDomain) {
        guard domain.rawValue != domainRaw else { return }
        domainRaw = domain.rawValue
        Wenku8Client.shared.use(domain: domain)
        Task {
            if case .expired = await account.verifySessionAfterSourceChange() {
                sessionNotice = "已切换到 \(domain.title)，当前域名的登录态已失效，请前往「我的 → 账号」重新登录。"
            }
        }
    }
}
