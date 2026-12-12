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

    var body: some View {
        TabView(selection: $selected) {
            Tab(Tool.downloads.title, systemImage: Tool.downloads.symbol, value: .downloads) {
                DownloadHome(library: library, openSettings: openSettings)
            }
            Tab(Tool.extract.title, systemImage: Tool.extract.symbol, value: .extract) {
                NavigationStack { ExtractHome(openSettings: openSettings) }
            }
            Tab(Tool.upscale.title, systemImage: Tool.upscale.symbol, value: .upscale) {
                NavigationStack { WorkspaceView(openSettings: openSettings) }
            }
            Tab(Tool.github.title, systemImage: Tool.github.symbol, value: .github) {
                NavigationStack { GitHubHome(openSettings: openSettings) }
            }
            Tab(Tool.ferry.title, systemImage: Tool.ferry.symbol, value: .ferry) {
                FerryRootView(openAppSettings: openSettings)
            }
        }
        .tabViewStyle(.tabBarOnly)
        .sheet(isPresented: $settingsShown) { AppSettings(library: library) }
    }

    private func openSettings() { settingsShown = true }

}

struct StreamRequest: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
    let context: RequestContext
    var choices: [StreamChoice]?
    var folder: DownloadLibrary.Folder?
}
