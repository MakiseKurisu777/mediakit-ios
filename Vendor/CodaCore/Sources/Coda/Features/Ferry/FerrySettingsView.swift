import SwiftUI

/// 设置页：网易云账号、转存偏好、云盘用量、关于。
struct FerrySettingsView: View {
    @ObservedObject private var prefs = FerryPreferences.shared
    @ObservedObject private var account = AccountStore.shared
    @StateObject private var accountsPresentation = MusicAccountsPresentation()
    @State private var usage: (used: Int64, total: Int64)?
    @State private var loadingUsage = false

    var body: some View {
        NavigationStack {
            Form {
                MusicAccountsSection(presentation: accountsPresentation)

                Section {
                    Picker("默认音质", selection: $prefs.defaultQuality) {
                        ForEach(qualityOptions, id: \.self) { item in
                            Text(item.displayName).tag(item)
                        }
                    }
                    Toggle("上传前确认", isOn: $prefs.confirmBeforeUpload)
                    Toggle("跳过云盘已有歌曲", isOn: $prefs.skipDuplicates)
                    Toggle("完成后通知", isOn: $prefs.notifyOnFinish)
                } header: {
                    Text("转存")
                } footer: {
                    Text("云盘是否去重按歌名与第一位歌手比对；匹配不上曲库时，云盘里不会显示封面和歌词。")
                }

                Section {
                    if let usage {
                        LabeledContent("已用", value: FerryFormat.bytes(usage.used))
                        LabeledContent("容量", value: usage.total > 0 ? FerryFormat.bytes(usage.total) : "未知")
                    } else {
                        Text(loadingUsage ? "读取中…" : "未读取")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button("刷新云盘用量") { loadUsage() }
                        .disabled(!NeteaseClient.shared.isLoggedIn || loadingUsage)
                } header: {
                    Text("云盘")
                } footer: {
                    if !NeteaseClient.shared.isLoggedIn {
                        Text("还没登录网易云，上传会失败。")
                    }
                }

                Section("关于") {
                    LabeledContent("版本", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")
                    Link("上游项目 Coda", destination: URL(string: "https://github.com/Wow-CaiCai/Coda")!)
                    Text("Ferry 基于 Coda v0.1.4 改造，遵循 AGPL-3.0-or-later。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("设置")
            .modifier(MusicAccountsPresenter(presentation: accountsPresentation))
            .task { loadUsage() }
        }
    }

    private var qualityOptions: [AudioQuality] {
        let declared = FerryPreflightService.declaredQualities()
        return declared.isEmpty ? [.standard, .higher, .exhigh, .lossless] : declared
    }

    private func loadUsage() {
        guard NeteaseClient.shared.isLoggedIn, !loadingUsage else { return }
        loadingUsage = true
        Task {
            let response = try? await NeteaseAPI.cloudSongs(limit: 1)
            await MainActor.run {
                usage = (used: response?.size ?? 0, total: response?.maxSize ?? 0)
                loadingUsage = false
            }
        }
    }
}
