import SwiftUI

@main
struct P2POfflineProApp: App {
    @StateObject private var store = AppStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            SplashContainerView()
                .environmentObject(store)
                .preferredColorScheme(store.preferences.useDarkTheme ? .dark : .light)
        }
        .onChange(of: scenePhase) { newPhase in
            if newPhase == .active {
                store.runAutomaticBackupIfNeeded()
            }
        }
    }
}
