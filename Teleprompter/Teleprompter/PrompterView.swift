import PDFKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// Hosts teleprompter.html (bundled with the app) in a full-screen web view.
struct PrompterView: UIViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true                 // camera preview plays in the page
        config.mediaTypesRequiringUserActionForPlayback = []

        let content = config.userContentController
        // Give the page a SpeechRecognition that is backed by Apple's Speech framework.
        content.addUserScript(WKUserScript(source: SpeechBridge.pageShim,
                                           injectionTime: .atDocumentStart,
                                           forMainFrameOnly: true))
        content.add(context.coordinator.speech, name: SpeechBridge.handlerName)
        // Orientation lock and PDF import, handled natively.
        content.add(context.coordinator, name: "orientation")
        content.add(context.coordinator, name: "pickFile")
        content.add(context.coordinator, name: "haptic")
        content.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "pdf")
        // State for the copy shown on an external display.
        content.add(ExternalDisplay.shared, name: "display")
        // Video recordings, saved to Photos.
        content.add(context.coordinator.recorder, name: "record")
        // The camera, run natively so recordings are stabilised. Its picture sits behind the page.
        content.addScriptMessageHandler(CameraController.shared, contentWorld: .page, name: "camera")

        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.bounces = false
        web.scrollView.isScrollEnabled = false                  // the script scrolls inside the page
        web.uiDelegate = context.coordinator
        context.coordinator.webView = web
        context.coordinator.speech.webView = web
        ExternalDisplay.shared.mainWebView = web
        context.coordinator.recorder.webView = web

        if let url = Bundle.main.url(forResource: "teleprompter", withExtension: "html") {
            web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }

        // Camera picture at the back, the see-through page on top.
        let container = UIView()
        container.backgroundColor = .black
        for view in [CameraController.shared.previewView, web] as [UIView] {
            view.frame = container.bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addSubview(view)
        }
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {}

    final class Coordinator: NSObject, WKUIDelegate, WKScriptMessageHandler, WKScriptMessageHandlerWithReply,
                             UIDocumentPickerDelegate {
        let speech = SpeechBridge()
        let recorder = RecordingSaver()
        weak var webView: WKWebView?

        // The page is our own bundled file, so let it use the camera without a second prompt.
        // iOS still asks the user once, using the camera usage description.
        func webView(_ webView: WKWebView,
                     requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo,
                     type: WKMediaCaptureType,
                     decisionHandler: @escaping (WKPermissionDecision) -> Void) {
            decisionHandler(.grant)
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            switch message.name {
            case "orientation": setOrientation(message.body as? String ?? "auto")
            case "pickFile": presentFilePicker()
            case "haptic": Haptics.play(message.body as? String ?? "light")
            default: break
            }
        }

        // "pickFile": show the Files picker, then hand the chosen file to the page.
        private func presentFilePicker() {
            var types: [UTType] = [.plainText, .text, .rtf, .pdf]
            if let docx = UTType("org.openxmlformats.wordprocessingml.document") { types.append(docx) }
            if let md = UTType(filenameExtension: "md") { types.append(md) }
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
            picker.delegate = self
            var top = webView?.window?.rootViewController
            while let next = top?.presentedViewController { top = next }
            top?.present(picker, animated: true)
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first, let data = try? Data(contentsOf: url),
                  let nameData = try? JSONSerialization.data(withJSONObject: [url.lastPathComponent]),
                  let nameJSON = String(data: nameData, encoding: .utf8) else { return }
            let b64 = data.base64EncodedString()
            webView?.evaluateJavaScript("window.__nativeFile(\(nameJSON)[0], '\(b64)')")
        }

        // "orientation": "auto" | "portrait" | "landscape"
        private func setOrientation(_ value: String) {
            let mask: UIInterfaceOrientationMask
            switch value {
            case "portrait": mask = .portrait
            case "landscape": mask = .landscape
            default: mask = AppDelegate.autoRotate
            }
            AppDelegate.orientationMask = mask
            guard let scene = webView?.window?.windowScene else { return }
            scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
        }

        // "pdf": base64 file contents in, plain text out.
        func userContentController(_ controller: WKUserContentController,
                                   didReceive message: WKScriptMessage,
                                   replyHandler: @escaping (Any?, String?) -> Void) {
            guard message.name == "pdf",
                  let base64 = message.body as? String,
                  let data = Data(base64Encoded: base64),
                  let document = PDFDocument(data: data) else {
                return replyHandler(nil, "Couldn’t read that PDF.")
            }
            let text = document.string ?? ""
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return replyHandler(nil, "That PDF has no selectable text (it may be a scan).")
            }
            replyHandler(text, nil)
        }
    }
}

/// Taps you can feel, for moments when your eyes are on the camera rather than the screen.
enum Haptics {
    static func play(_ kind: String) {
        switch kind {
        case "success": UINotificationFeedbackGenerator().notificationOccurred(.success)
        case "warning": UINotificationFeedbackGenerator().notificationOccurred(.warning)
        case "medium": UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        default: UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }
}
