import SwiftUI

/// Ferry 的界面常量，与 MediaKit 的白底、浅灰输入、克制强调色保持一致。
enum FerryTheme {
    /// 展开区、输入框等次级容器的浅灰底。
    static let cardFill = Color(red: 0.949, green: 0.954, blue: 0.967)
    /// 输入框与次级容器的圆角。
    static let fieldRadius: CGFloat = 10
}

/// 统一的封面缩略图，避免每个页面重复写 AsyncImage 分支。
struct FerryCover: View {
    let url: URL?
    var size: CGFloat = 44

    var body: some View {
        AsyncImage(url: url) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                ZStack {
                    Color.secondary.opacity(0.12)
                    Image(systemName: "music.note")
                        .font(.system(size: size * 0.34))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: size * 0.18, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.06)))
    }
}

/// 预检结果的小标签：封面 / 歌词 / 曲库匹配。
struct FerryStatusChip: View {
    enum State {
        case yes, no, unknown
    }

    let title: String
    let state: State

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
            Text(title)
                .font(.system(size: 11, weight: .medium))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(color.opacity(0.12), in: Capsule())
    }

    private var icon: String {
        switch state {
        case .yes: return "checkmark"
        case .no: return "xmark"
        case .unknown: return "questionmark"
        }
    }

    private var color: Color {
        switch state {
        case .yes: return .green
        case .no: return .orange
        case .unknown: return .secondary
        }
    }
}

struct FerryEmptyState: View {
    let icon: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title).font(.headline)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .listRowBackground(Color.clear)
    }
}

enum FerryFormat {
    static func duration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "--:--" }
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    static func bytes(_ value: Int64?) -> String {
        guard let value, value > 0 else { return "未知" }
        return ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    static func speed(_ value: Double) -> String {
        guard value > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .file) + "/s"
    }

    static func remaining(_ task: FerryTask) -> String {
        guard task.speed > 1, task.expected > task.received else { return "" }
        let seconds = Double(task.expected - task.received) / task.speed
        guard seconds.isFinite, seconds > 0, seconds < 3600 else { return "" }
        return "剩 \(Int(seconds)) 秒"
    }
}
