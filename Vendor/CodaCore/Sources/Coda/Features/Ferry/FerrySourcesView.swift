import SwiftUI
import UniformTypeIdentifiers

/// 音源页：推荐一键导入、启用开关、延迟检测、手动导入。
struct FerrySourcesView: View {
    @ObservedObject private var store = CustomSourceStore.shared
    @StateObject private var fileImporter = FilePicker()

    @State private var link = ""
    @State private var importingRecommended = false
    @State private var importingName: String?
    @State private var errorMessage: String?
    @State private var statusNote: String?

    var body: some View {
        NavigationStack {
            List {
                recommendedSection
                importedSection
                manualSection
                if let errorMessage {
                    Section {
                        Text(errorMessage).font(.footnote).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("音源")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("全部检测") { store.measureLatencies() }
                        .disabled(store.sources.isEmpty)
                }
            }
            .filePickerHost(fileImporter)
            .onChange(of: statusNote) { _ in
                if let note = statusNote { ToastCenter.shared.show(note) }
            }
        }
    }

    private var recommendedSection: some View {
        Section {
            ForEach(FerryRecommendedSource.all) { item in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name).font(.subheadline.weight(.medium))
                        Text(item.note).font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if isImported(item) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    } else if importingName == item.id {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("导入") { importOne(item) }
                            .font(.caption)
                            .buttonStyle(.borderless)
                    }
                }
            }
            Button {
                importAllRecommended()
            } label: {
                HStack {
                    if importingRecommended { ProgressView().controlSize(.small) }
                    Text(importingRecommended ? "正在导入…" : "一键导入全部")
                }
            }
            .disabled(importingRecommended)
        } header: {
            Text("推荐音源")
        } footer: {
            Text("每个源带三个镜像（jsDelivr / gh-proxy / 直连），失败自动换下一个。")
        }
    }

    @ViewBuilder
    private var importedSection: some View {
        Section {
            if store.sources.isEmpty {
                Text("还没有导入任何音源").font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(store.sources) { source in
                sourceRow(source)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            store.remove(source.id)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                    .contextMenu {
                        Button("检测延迟") { _ = store.measureLatency(source.id) }
                        Button("置顶") { moveToTop(source) }
                        Button("删除", role: .destructive) { store.remove(source.id) }
                    }
            }
        } header: {
            HStack {
                Text("已导入 · \(store.sources.count)")
                Spacer()
                if !store.sources.isEmpty {
                    Text("顺序即优先级").font(.caption2).foregroundStyle(.tertiary)
                }
            }
        } footer: {
            if let note = statusNote {
                Text(note).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private var manualSection: some View {
        Section {
            HStack(spacing: 8) {
                TextField("粘贴 .js 链接", text: $link)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(FerryTheme.cardFill, in: RoundedRectangle(cornerRadius: FerryTheme.fieldRadius, style: .continuous))
                    .submitLabel(.go)
                    .onSubmit { importLink() }
                Button("导入") { importLink() }
                    .buttonStyle(.borderless)
                    .disabled(link.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Button {
                pickFile()
            } label: {
                Label("从文件导入", systemImage: "doc.badge.plus")
            }
        } header: {
            Text("手动导入")
        } footer: {
            Text("只导入你信任的脚本。脚本以 JavaScript 在本机运行，能访问网络。")
        }
    }

    private func sourceRow(_ source: CustomSource) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor(source))
                    .frame(width: 7, height: 7)
                Text(source.name).font(.subheadline.weight(.medium)).lineLimit(1)
                Spacer()
                Toggle("", isOn: Binding(
                    get: { source.isEnabled },
                    set: { store.setEnabled(source.id, $0) }
                ))
                .labelsHidden()
                .controlSize(.mini)
            }
            HStack(spacing: 8) {
                if !source.version.isEmpty {
                    Text("v\(source.version)").font(.caption2).foregroundStyle(.tertiary)
                }
                Text(FerryPlatformName.summary(source.capabilities))
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Text(latencyText(source)).font(.caption2).foregroundStyle(.tertiary)
            }
            if case .failed(let reason)? = store.statuses[source.id] {
                Text(reason).font(.caption2).foregroundStyle(.red).lineLimit(2)
            }
        }
        .padding(.vertical, 3)
    }

    private func statusColor(_ source: CustomSource) -> Color {
        switch store.statuses[source.id] {
        case .ready?: return .green
        case .failed?: return .red
        case .loading?: return .orange
        default: return .secondary
        }
    }

    private func latencyText(_ source: CustomSource) -> String {
        switch store.latencies[source.id] {
        case .measuring?: return "检测中…"
        case .measured(let ms)?: return "\(ms) ms"
        case .failed?: return "检测失败"
        case nil: return "未检测"
        }
    }

    private func isImported(_ item: FerryRecommendedSource) -> Bool {
        store.sources.contains { imported in
            imported.name.localizedCaseInsensitiveContains(item.name)
                || item.name.localizedCaseInsensitiveContains(imported.name)
        }
    }

    private func importOne(_ item: FerryRecommendedSource) {
        guard importingName == nil else { return }
        importingName = item.id
        errorMessage = nil
        Task {
            let result = await importWithMirrors(item)
            await MainActor.run {
                importingName = nil
                switch result {
                case .success(let name): statusNote = "已导入 \(name)"
                case .failure(let message): errorMessage = "「\(item.name)」导入失败：\(message)"
                }
            }
        }
    }

    private func importAllRecommended() {
        guard !importingRecommended else { return }
        importingRecommended = true
        errorMessage = nil
        Task {
            let pending = FerryRecommendedSource.all.filter { !isImported($0) }
            var ok = 0
            var failures: [String] = []
            for item in pending {
                let result = await importWithMirrors(item)
                switch result {
                case .success: ok += 1
                case .failure(let message): failures.append("\(item.name)：\(message)")
                }
            }
            await MainActor.run {
                importingRecommended = false
                statusNote = "导入完成：成功 \(ok) 个"
                if !failures.isEmpty { errorMessage = failures.joined(separator: "\n") }
            }
        }
    }

    private enum ImportOutcome {
        case success(String)
        case failure(String)
    }

    private func importWithMirrors(_ item: FerryRecommendedSource) async -> ImportOutcome {
        var lastMessage = "所有镜像都不可用"
        for mirror in item.mirrors {
            do {
                let source = try await store.importOnline(mirror)
                return .success(source.name)
            } catch {
                lastMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
        return .failure(lastMessage)
    }

    private func importLink() {
        let address = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return }
        errorMessage = nil
        Task {
            do {
                let source = try await store.importOnline(address)
                await MainActor.run {
                    link = ""
                    statusNote = "已导入 \(source.name)"
                }
            } catch {
                await MainActor.run {
                    errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
            }
        }
    }

    private func pickFile() {
        fileImporter.present(CustomSourcesPresentation.scriptContentTypes, asCopy: true) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                do {
                    let data = try Data(contentsOf: url)
                    Task {
                        do {
                            let source = try await store.importScript(data, fileName: url.lastPathComponent)
                            await MainActor.run { statusNote = "已导入 \(source.name)" }
                        } catch {
                            await MainActor.run {
                                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                            }
                        }
                    }
                } catch {
                    errorMessage = error.localizedDescription
                }
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
    }

    private func moveToTop(_ source: CustomSource) {
        guard let index = store.sources.firstIndex(where: { $0.id == source.id }), index > 0 else { return }
        store.move(fromOffsets: IndexSet(integer: index), toOffset: 0)
    }
}
