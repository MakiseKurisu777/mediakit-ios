import SwiftUI
import LocalPlayerEngine

@main
struct MediaKitApp: App {
    @UIApplicationDelegateAdaptor(PlayerOrientationDelegate.self) private var orientation
    @StateObject private var library = DownloadLibrary()

    init() {
        LocalMediaImporter.registerDefaults()
    }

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
        case downloads, extract, upscale, github

        var title: LocalizedStringKey {
            switch self {
            case .downloads: "下载"
            case .extract: "提取"
            case .upscale: "超分"
            case .github: "GitHub"
            }
        }

        var symbol: String {
            switch self {
            case .downloads: "arrow.down.to.line"
            case .extract: "photo.on.rectangle"
            case .upscale: "viewfinder"
            case .github: "shippingbox"
            }
        }
    }

    @State private var selected = Tool.downloads
    @State private var settingsShown = false
    @State private var incomingPlayback: MoviePlaybackRequest?
    @State private var incomingMessage: String?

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
        }
        .tabViewStyle(.tabBarOnly)
        .sheet(isPresented: $settingsShown) { AppSettings(library: library) }
        .modifier(MoviePlayerPresenter(request: $incomingPlayback))
        .onOpenURL { url in handleIncomingURL(url) }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            library.refresh()
        }
        .alert("外挂字幕", isPresented: Binding(get: { incomingMessage != nil }, set: { if !$0 { incomingMessage = nil } })) {
            Button("好", role: .cancel) { incomingMessage = nil }
        } message: {
            Text(incomingMessage ?? "")
        }
    }

    private func handleIncomingURL(_ url: URL) {
        let docs = DownloadLibrary.documentsRootURL()
        if MediaFileSupport.isVideo(url) {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let target: URL
            if MediaFileSupport.relativePath(of: url, under: docs) != nil {
                target = url
            } else {
                do {
                    let dest = MediaFileSupport.uniqueDestination(for: url.lastPathComponent, in: docs)
                    try FileManager.default.copyItem(at: url, to: dest)
                    target = dest
                } catch {
                    incomingMessage = "无法导入视频：\(error.localizedDescription)"
                    return
                }
            }
            library.refresh()
            selected = .downloads
            incomingPlayback = MoviePlaybackRequest(url: target, forceUniversal: !MediaFileSupport.isAVPlayerNativeContainer(target))
            return
        }
        if MediaFileSupport.isSubtitle(url) {
            guard let saved = LocalMediaImporter.persistSubtitle(url) else {
                incomingMessage = "无法保存字幕文件，请确认字幕未损坏。"
                return
            }
            library.refresh()
            if LocalPlaybackSession.hasActiveSession {
                NotificationCenter.default.post(name: .mediaKitExternalSubtitleOpened, object: nil, userInfo: ["url": saved])
                return
            }
            // Find a matching video in library and open it so user sees subtitles right away.
            let stem = saved.deletingPathExtension().lastPathComponent
            let all = library.movies
            let candidates = all.filter { movie in
                let vStem = movie.title
                return stem == vStem || stem.lowercased().hasPrefix(vStem.lowercased() + ".") || stem.lowercased().hasPrefix(vStem.lowercased() + " ") || vStem.lowercased().hasPrefix(stem.lowercased())
            }
            if let best = candidates.sorted(by: { $0.title.count < $1.title.count }).first {
                UserDefaults.standard.set(saved.path, forKey: "player.pendingOpenedSubtitlePath")
                selected = .downloads
                incomingPlayback = MoviePlaybackRequest(url: best.url, forceUniversal: true)
            } else {
                incomingMessage = "字幕已保存到「文件 → MediaKit → Subtitles」。\n你也可以在视频右侧「⋯ → 加载外挂字幕」中为它选择字幕，或在播放器「字幕」面板中直接导入。"
            }
        }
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
