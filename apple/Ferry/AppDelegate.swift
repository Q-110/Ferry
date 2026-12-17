import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        _ = BackgroundTransferManager.shared
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        if identifier == BackgroundTransferManager.sessionIdentifier {
            BackgroundTransferManager.shared.setBackgroundCompletionHandler(completionHandler)
            Task { @MainActor in
                await AppStore.shared.start()
            }
        } else {
            completionHandler()
        }
    }
}
