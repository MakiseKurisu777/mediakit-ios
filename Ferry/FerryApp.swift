import SwiftUI
import CodaCore

@main
struct FerryApp: App {
    var body: some Scene {
        WindowGroup {
            FerryRootView()
                .tint(Color(red: 0.11, green: 0.36, blue: 0.89))
                .preferredColorScheme(.light)
        }
    }
}
