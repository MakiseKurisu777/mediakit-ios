import SwiftUI

public struct FerryRootView: View {
    @StateObject private var player = PlayerService.shared
    @StateObject private var account = AccountStore.shared
    @StateObject private var settings = SettingsManager.shared
    @StateObject private var toasts = ToastCenter.shared
    @State private var page: Page = .transfer
    private let openAppSettings: (() -> Void)?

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

    public init(openAppSettings: (() -> Void)? = nil) {
        self.openAppSettings = openAppSettings
    }

    public var body: some View {

        NavigationStack {
            ZStack {
                FerryTransferView(isActive: page == .transfer)
                    .modifier(PageVisibility(isVisible: page == .transfer))
                FerryTasksView(isActive: page == .tasks)
                    .modifier(PageVisibility(isVisible: page == .tasks))
                FerrySourcesView(isActive: page == .sources)
                    .modifier(PageVisibility(isVisible: page == .sources))
                FerrySettingsView().modifier(PageVisibility(isVisible: page == .settings))
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                Picker("Ferry 页面", selection: $page) {
                    ForEach(Page.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 6)
                .background(Color(uiColor: .systemGroupedBackground))
            }
            .navigationTitle("Ferry")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                if let openAppSettings {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("设置", systemImage: "gearshape", action: openAppSettings)
                            .accessibilityIdentifier("app.settings")
                    }
                }
            }
        }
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
