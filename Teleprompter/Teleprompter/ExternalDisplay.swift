import UIKit
import WebKit

/// Shows a copy of the prompter on an external display (HDMI adapter or AirPlay) while the phone
/// keeps the controls. The phone's page sends its state through the "display" message handler,
/// and this forwards it to a second copy of the page running in display mode.
final class ExternalDisplay: NSObject, WKScriptMessageHandler {
    static let shared = ExternalDisplay()
    weak var mainWebView: WKWebView?
    private var displayWebView: WKWebView?

    /// Creates the web view shown on the external display.
    func attach() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "display")
        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.backgroundColor = .black
        web.scrollView.backgroundColor = .black
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.isScrollEnabled = false
        if let url = Bundle.main.url(forResource: "teleprompter", withExtension: "html"),
           let displayURL = URL(string: url.absoluteString + "#display") {
            web.loadFileURL(displayURL, allowingReadAccessTo: url.deletingLastPathComponent())
        }
        displayWebView = web
        return web
    }

    func detach() {
        displayWebView?.configuration.userContentController.removeScriptMessageHandler(forName: "display")
        displayWebView = nil
        notifyMain(false)
    }

    private func notifyMain(_ connected: Bool) {
        mainWebView?.evaluateJavaScript("window.__displayConnected && window.__displayConnected(\(connected))")
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? String else { return }
        if message.webView === displayWebView {
            if body == "ready" { notifyMain(true) }   // display page loaded: ask the phone for everything
            return
        }
        if body == "hello" {                          // phone page loaded
            if displayWebView != nil { notifyMain(true) }
            return
        }
        // Anything else is a JSON state message from the phone.
        displayWebView?.evaluateJavaScript("window.__display && window.__display(\(body))")
    }
}

/// Scene used when iOS connects an external display.
final class ExternalDisplaySceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let controller = UIViewController()
        controller.view = ExternalDisplay.shared.attach()
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = controller
        window.isHidden = false
        self.window = window
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        ExternalDisplay.shared.detach()
        window = nil
    }
}
