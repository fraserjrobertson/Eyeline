import UIKit

/// An external display (HDMI adapter or AirPlay) shows the script alone, kept on the same words as
/// the phone, while the phone keeps the controls.
final class ExternalDisplaySceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let controller = UIViewController()
        controller.view.backgroundColor = .black
        let canvas = PrompterCanvas(frame: windowScene.coordinateSpace.bounds)
        canvas.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        controller.view.addSubview(canvas)
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = controller
        window.isHidden = false
        self.window = window
        DispatchQueue.main.async { Prompter.shared.attachDisplay(canvas) }
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        Prompter.shared.detachDisplay()
        window = nil
    }
}
