import SwiftUI
import CodaCore

@main
struct MediaKitApp: App {
    @UIApplicationDelegateAdaptor(PlayerOrientationDelegate.self) private var orientation
    @StateObject private var library = DownloadLibrary()
    var body: some Scene {
        WindowGroup {
            ToolBoxView(library: library)
                .tint(appTint)
                .preferredColorScheme(.light)
        }
    }
}

let appTint = Color(red: 0.11, green: 0.36, blue: 0.89)
let fieldFill = Color(red: 0.949, green: 0.954, blue: 0.967)

private struct ToolBoxView: View {
    let library: DownloadLibrary

    private enum Tool: Int, CaseIterable {
        case downloads, extract, upscale, github, ferry

        var title: LocalizedStringKey {
            switch self {
            case .downloads: "下载"
            case .extract: "提取"
            case .upscale: "超分"
            case .github: "GitHub"
            case .ferry: "Ferry"
            }
        }

        var symbol: String {
            switch self {
            case .downloads: "arrow.down.to.line"
            case .extract: "photo.on.rectangle"
            case .upscale: "viewfinder"
            case .github: "shippingbox"
            case .ferry: "ferry"
            }
        }
    }

    @State private var selected = Tool.downloads
    @State private var settingsShown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .caption2) private var tabWidth = 72.0
    private var itemWidth: CGFloat { min(tabWidth, 92) }

    var body: some View {
        tabs
            .sheet(isPresented: $settingsShown) { AppSettings(library: library) }
    }

    @ViewBuilder
    private var tabs: some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            tabletTabs
        } else {
            TabView(selection: $selected) {
                Tab(Tool.downloads.title, systemImage: Tool.downloads.symbol, value: .downloads) {
                    downloads
                }
                Tab(Tool.extract.title, systemImage: Tool.extract.symbol, value: .extract) {
                    extractor
                }
                Tab(Tool.upscale.title, systemImage: Tool.upscale.symbol, value: .upscale) {
                    upscaler
                }
                Tab(Tool.github.title, systemImage: Tool.github.symbol, value: .github) {
                    github
                }
                Tab(Tool.ferry.title, systemImage: Tool.ferry.symbol, value: .ferry) {
                    FerryRootView()
                }
            }
            .tabViewStyle(.tabBarOnly)
        }
    }

    private func openSettings() { settingsShown = true }

    private var downloads: some View {
        DownloadHome(library: library, openSettings: selected == .downloads ? openSettings : nil)
    }

    private var extractor: some View {
        NavigationStack { ExtractHome(openSettings: selected == .extract ? openSettings : nil) }
    }

    private var upscaler: some View {
        NavigationStack { WorkspaceView(openSettings: selected == .upscale ? openSettings : nil) }
    }

    private var github: some View {
        NavigationStack { GitHubHome(openSettings: selected == .github ? openSettings : nil) }
    }

    // Regular-width native iPad tabs are top-aligned. Keep the bottom placement for tablets.
    private var tabletTabs: some View {
        VStack(spacing: 0) {
            ZStack {
                downloads.modifier(Visibility(isSelected: selected == .downloads))
                extractor.modifier(Visibility(isSelected: selected == .extract))
                upscaler.modifier(Visibility(isSelected: selected == .upscale))
                github.modifier(Visibility(isSelected: selected == .github))
                FerryRootView().modifier(Visibility(isSelected: selected == .ferry))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            tabBar
                .padding(.horizontal, 12)
                .padding(.vertical, 3)
        }
        .background(Color.white)
    }

    private var tabBar: some View {
        tabButtons
            .background { tabBackground.allowsHitTesting(false).accessibilityHidden(true) }
    }

    private var tabButtons: some View {
        HStack(spacing: 2) {
            ForEach(Tool.allCases, id: \.self) { tool in
                let isSelected = selected == tool
                Button {
                    guard !isSelected else { return }
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                    to: nil, from: nil, for: nil)
                    withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.78)) {
                        selected = tool
                    }
                } label: {
                    Label {
                        Text(tool.title).font(.caption2.weight(.semibold))
                    } icon: {
                        Image(systemName: tool.symbol).font(.system(size: 18, weight: .semibold))
                    }
                    .labelStyle(ToolLabelStyle())
                    .foregroundStyle(isSelected ? appTint : Color.primary)
                    .frame(width: itemWidth)
                    .frame(minHeight: 44)
                    .contentShape(Capsule())
                }
                .buttonStyle(PressFeedback())
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("tool.\(tool)")
            }
        }
        .padding(4)
    }

    @ViewBuilder
    private var tabBackground: some View {
        if #available(iOS 26.0, *) {
            ZStack {
                Color.clear.glassEffect(.regular, in: .capsule)
                selectionBackground {
                    Color.clear.glassEffect(.regular.tint(appTint.opacity(0.13)), in: .capsule)
                }
            }
        } else {
            ZStack {
                Capsule().fill(.regularMaterial)
                Capsule().strokeBorder(.quaternary, lineWidth: 1)
                selectionBackground { Capsule().fill(appTint.opacity(0.10)) }
            }
        }
    }

    private func selectionBackground<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        let background = content()
        return GeometryReader { geometry in
            background
                .frame(width: itemWidth, height: max(0, geometry.size.height - 8))
                .offset(x: 4 + CGFloat(selected.rawValue) * (itemWidth + 2), y: 4)
        }
    }

    private struct Visibility: ViewModifier {
        let isSelected: Bool

        func body(content: Content) -> some View {
            content
                .opacity(isSelected ? 1 : 0)
                .allowsHitTesting(isSelected)
                .accessibilityHidden(!isSelected)
        }
    }

    private struct ToolLabelStyle: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            VStack(spacing: 3) {
                configuration.icon
                configuration.title
            }
        }
    }

}

struct StreamRequest: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
    let context: RequestContext
    var choices: [StreamChoice]?
    var folder: DownloadLibrary.Folder?
}
