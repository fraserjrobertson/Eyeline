import SwiftUI

@main
struct TeleprompterApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
                // Swipes on the controls sheet near the bottom edge reach the app first;
                // a second swipe still goes Home.
                .defersSystemGestures(on: .bottom)
                // Keep the screen awake while the app is open.
                .onAppear {
                    UIApplication.shared.isIdleTimerDisabled = true
                    #if targetEnvironment(macCatalyst)
                    // On a Mac, keep the window big enough for the script and its controls
                    for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
                        scene.sizeRestrictions?.minimumSize = CGSize(width: 420, height: 560)
                    }
                    #endif
                }
                .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        }
    }
}

/// Holds the orientation lock chosen in Settings.
final class AppDelegate: NSObject, UIApplicationDelegate {
    static let autoRotate: UIInterfaceOrientationMask =
        UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
    static var orientationMask = autoRotate

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.orientationMask
    }

    /// An external display (HDMI adapter or AirPlay) gets its own text-only copy of the prompter.
    func application(_ application: UIApplication,
                     configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        if connectingSceneSession.role == .windowExternalDisplayNonInteractive {
            config.delegateClass = ExternalDisplaySceneDelegate.self
        }
        return config
    }
}
