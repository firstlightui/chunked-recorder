import UIKit

final class RecorderScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
}

// A hosted test bundle has an application Keychain access group.
@main final class AppDelegate: UIResponder, UIApplicationDelegate {
    override init() {
        super.init()
        ChunkedRecorder.registerBackgroundTasks()
    }
}
