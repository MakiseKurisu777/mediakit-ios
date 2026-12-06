import SwiftUI

/// Ferry 的根容器。放在 CodaCore 内是为了直接复用核心 API（它们都是 internal）。
///
/// 外层 App（MediaKit）把 Ferry 挂在自己的底部标签栏里，所以这里不能再带一层
/// TabView，否则会出现两层标签栏。改用顶部分段控件切换四个页面，并且四个页面
/// 同时保活，切走再切回时搜索结果、展开状态和输入内容都还在。
public struct FerryRootView: View {
    @StateObject private var player = PlayerService.shared
    @StateObject private var account = AccountStore.shared
    @StateObject private var settings = SettingsManager.shared
    @StateObject private var toasts = ToastCenter.shared
    @State private var page: Page = .transfer

    private enum Page: String, CaseIterable, Identifiable {
        case transfer, tasks, sources, settings

        var id: String { rawValue }

        var title: String {
            switch self {
            case .transfer: "转存"
            case .tasks: "任务"
            case .sources: "音源"
            case .settings: "设置"
            }
        }
    }

    public init() {}

    public var body: some View {
        VStack(spacing: 0) {
            Picker("Ferry 页面", selection: $page) {
                ForEach(Page.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color(.systemBackground))
            Divider()
            ZStack {
                FerryTransferView().modifier(PageVisibility(isVisible: page == .transfer))
                FerryTasksView().modifier(PageVisibility(isVisible: page == .tasks))
                FerrySourcesView().modifier(PageVisibility(isVisible: page == .sources))
                FerrySettingsView().modifier(PageVisibility(isVisible: page == .settings))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(.systemGroupedBackground))
        .environmentObject(player)
        .environmentObject(account)
        .environmentObject(settings)
        .environmentObject(toasts)
    }

    private struct PageVisibility: ViewModifier {
        let isVisible: Bool

        func body(content: Content) -> some View {
            content
                .opacity(isVisible ? 1 : 0)
                .allowsHitTesting(isVisible)
                .accessibilityHidden(!isVisible)
        }
    }
}
