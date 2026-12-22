import Foundation

/// Ferry 自己的偏好，和 Coda 的播放设置分开，避免影响不会用到的播放器选项。
@MainActor
final class FerryPreferences: ObservableObject {
    static let shared = FerryPreferences()

    @Published var defaultQuality: AudioQuality { didSet { defaults.set(defaultQuality.rawValue, forKey: Key.quality) } }
    @Published var confirmBeforeUpload: Bool { didSet { defaults.set(confirmBeforeUpload, forKey: Key.confirm) } }
    @Published var autoFallback: Bool { didSet { defaults.set(autoFallback, forKey: Key.fallback) } }
    @Published var skipDuplicates: Bool { didSet { defaults.set(skipDuplicates, forKey: Key.dedupe) } }
    @Published var notifyOnFinish: Bool { didSet { defaults.set(notifyOnFinish, forKey: Key.notify) } }

    private let defaults = UserDefaults.standard

    private enum Key {
        static let quality = "ferry.defaultQuality"
        static let confirm = "ferry.confirmBeforeUpload"
        static let fallback = "ferry.autoFallback"
        static let dedupe = "ferry.skipDuplicates"
        static let notify = "ferry.notifyOnFinish"
    }

    private init() {
        defaultQuality = defaults.string(forKey: Key.quality).flatMap(AudioQuality.init) ?? .exhigh
        confirmBeforeUpload = defaults.object(forKey: Key.confirm) as? Bool ?? true
        autoFallback = defaults.object(forKey: Key.fallback) as? Bool ?? true
        skipDuplicates = defaults.object(forKey: Key.dedupe) as? Bool ?? true
        notifyOnFinish = defaults.object(forKey: Key.notify) as? Bool ?? true
    }

    /// Highest tier the enabled TX sources claim, used for estimates only.
    var advertisedQuality: AudioQuality? {
        FerryPreflightService.declaredMaxQuality()
    }
}
