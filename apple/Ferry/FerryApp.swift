import SwiftUI

@main
@MainActor
struct FerryApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = AppStore.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView(store: store)
                .task {
                    await store.start()
                    if scenePhase == .active {
                        await store.didBecomeActive()
                    }
                }
                .onChange(of: scenePhase) { _, newPhase in
                    Task {
                        switch newPhase {
                        case .active:
                            await store.didBecomeActive()
                        case .background:
                            await store.didBecomeInactive()
                        default:
                            break
                        }
                    }
                }
                .onOpenURL { url in
                    Task {
                        await store.handleOpenedFileURLs([url])
                    }
                }
        }
    }
}
