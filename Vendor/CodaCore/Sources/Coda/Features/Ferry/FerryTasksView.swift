import SwiftUI

/// 任务页：进行中 / 已完成 / 失败，展开可见每一步的时间线。
struct FerryTasksView: View {
    @ObservedObject private var coordinator = FerryCoordinator.shared
    @State private var expanded: UUID?

    private var active: [FerryTask] {
        coordinator.tasks.filter { !$0.phase.isTerminal }
    }

    private var finished: [FerryTask] {
        coordinator.tasks.filter { $0.phase == .done }
    }

    private var failed: [FerryTask] {
        coordinator.tasks.filter { $0.phase == .failed }
    }

    var body: some View {
        NavigationStack {
            List {
                if coordinator.tasks.isEmpty {
                    Section {
                        FerryEmptyState(icon: "list.bullet.rectangle",
                                        title: "还没有任务",
                                        message: "在「转存」里搜歌并确认后，这里会显示解析、下载、上传的实时进度。")
                    }
                }
                if !active.isEmpty { section("进行中", active) }
                if !failed.isEmpty { section("失败", failed) }
                if !finished.isEmpty { section("已完成", finished) }
                if !coordinator.history.isEmpty {
                    Section {
                        NavigationLink("查看历史记录") { FerryHistoryView() }
                    }
                }
            }
            .navigationTitle("任务")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("清空已完成") { coordinator.clearFinished() }
                        Button("停止全部", role: .destructive) { coordinator.cancelAll() }
                            .disabled(active.isEmpty)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
    }

    private func section(_ title: String, _ tasks: [FerryTask]) -> some View {
        Section("\(title) · \(tasks.count)") {
            ForEach(tasks) { task in
                taskRow(task)
            }
        }
    }

    private func taskRow(_ task: FerryTask) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: task.phase.icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(color(for: task.phase))
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(task.song.name).font(.subheadline.weight(.medium)).lineLimit(1)
                    Text(task.song.artists).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Text(task.phase.title)
                    .font(.caption2)
                    .foregroundStyle(color(for: task.phase))
            }

            if task.phase == .downloading, let progress = task.progress {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                HStack {
                    Text("\(FerryFormat.bytes(task.received)) / \(FerryFormat.bytes(task.expected))")
                    Spacer()
                    Text(FerryFormat.speed(task.speed))
                    Text(FerryFormat.remaining(task))
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }

            if task.phase == .uploading {
                ProgressView().progressViewStyle(.linear)
            }

            if let error = task.error {
                Text(error).font(.caption2).foregroundStyle(.red)
            }

            HStack(spacing: 8) {
                if let source = task.sourceName {
                    Text("音源 \(source)").font(.caption2).foregroundStyle(.secondary)
                }
                if let quality = task.servedQuality {
                    Text(quality).font(.caption2).foregroundStyle(.secondary)
                }
                if let tagged = task.tagged {
                    Text(tagged).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if task.phase == .failed {
                    Button("重试") { coordinator.retry(task.id) }
                        .font(.caption2)
                        .buttonStyle(.borderless)
                }
                Button(expanded == task.id ? "收起" : "详情") {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        expanded = expanded == task.id ? nil : task.id
                    }
                }
                .font(.caption2)
                .buttonStyle(.borderless)
            }

            if expanded == task.id {
                VStack(alignment: .leading, spacing: 4) {
                    if let preferred = task.preferredSourceName {
                        Text("指定音源：\(preferred)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(task.log) { entry in
                        HStack(alignment: .top, spacing: 6) {
                            Text(entry.at, style: .time)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.tertiary)
                            Text(entry.text).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(8)
                .background(FerryTheme.cardFill, in: RoundedRectangle(cornerRadius: FerryTheme.fieldRadius, style: .continuous))
            }
        }
        .padding(.vertical, 4)
    }

    private func color(for phase: FerryPhase) -> Color {
        switch phase {
        case .done: return .green
        case .failed: return .red
        case .queued: return .secondary
        default: return .accentColor
        }
    }
}

struct FerryHistoryView: View {
    @ObservedObject private var coordinator = FerryCoordinator.shared

    var body: some View {
        List {
            ForEach(coordinator.history) { record in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(record.name).font(.subheadline).lineLimit(1)
                        Spacer()
                        Image(systemName: record.success ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(record.success ? Color.green : Color.red)
                    }
                    Text(record.artists).font(.caption2).foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Text(record.date, style: .date).font(.caption2).foregroundStyle(.tertiary)
                        if let source = record.source { Text(source).font(.caption2).foregroundStyle(.tertiary) }
                        if let quality = record.servedQuality { Text(quality).font(.caption2).foregroundStyle(.tertiary) }
                    }
                    if let error = record.error {
                        Text(error).font(.caption2).foregroundStyle(.red)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .navigationTitle("历史记录")
        .toolbar {
            Button("清空") { coordinator.clearHistory() }
        }
    }
}
