import Foundation
import AetherEngine

public enum LocalPlayerEngineInfo {
    public static let engineVersion = "7.86.0"

    @MainActor
    public static func smokeCheck() async throws -> String {
        let engine = try AetherEngine()
        return "LocalPlayerEngine OK (\(engineVersion)) engine=\(type(of: engine))"
    }
}
