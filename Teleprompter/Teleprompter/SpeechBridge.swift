import AVFoundation
import Speech
import WebKit

/// Runs speech recognition natively (Apple's Speech framework) and feeds the results to the page,
/// which sees it as the standard web `SpeechRecognition` API. Web speech recognition is not
/// reliably available inside an app's web view, so this stands in for it.
final class SpeechBridge: NSObject, WKScriptMessageHandler {
    static let handlerName = "speech"

    weak var webView: WKWebView?

    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var generation = 0   // ignores callbacks from a session that has been stopped

    override init() {
        super.init()
        // The mic restarted: end this session so the page starts a fresh one in the new format.
        NotificationCenter.default.addObserver(forName: Microphone.restarted, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.task != nil else { return }
            self.stop()
            self.send("end", "")
        }
    }

    // MARK: Messages from the page

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let cmd = body["cmd"] as? String else { return }
        switch cmd {
        case "start": authoriseAndStart(lang: body["lang"] as? String)
        default: stop()
        }
    }

    // MARK: Recognition

    private func authoriseAndStart(lang: String?) {
        SFSpeechRecognizer.requestAuthorization { status in
            DispatchQueue.main.async {
                guard status == .authorized else { return self.fail("not-allowed") }
                AVAudioApplication.requestRecordPermission { granted in
                    DispatchQueue.main.async {
                        granted ? self.start(lang: lang) : self.fail("not-allowed")
                    }
                }
            }
        }
    }

    private func start(lang: String?) {
        stop()
        let locale = lang.map { Locale(identifier: $0) } ?? .current
        guard let recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer(),
              recognizer.isAvailable else { return fail("network") }   // busy for a moment: the page tries again

        do {
            let req = SFSpeechAudioBufferRecognitionRequest()
            req.shouldReportPartialResults = true
            if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
            request = req

            // Shared with video recording, so both can use the mic at once.
            try Microphone.shared.add("speech") { [weak req] buffer in req?.append(buffer) }

            let gen = generation
            task = recognizer.recognitionTask(with: req) { [weak self] result, error in
                DispatchQueue.main.async {
                    guard let self, gen == self.generation else { return }
                    if let result { self.send("result", result.bestTranscription.formattedString) }
                    if error != nil || result?.isFinal == true {
                        // Session ended (silence, time limit). The page restarts it if still listening.
                        self.stop()
                        self.send("end", "")
                    }
                }
            }
        } catch {
            stop()
            fail("audio-capture")
        }
    }

    func stop() {
        generation += 1
        Microphone.shared.remove("speech")
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
    }

    // MARK: Messages to the page

    private func fail(_ error: String) {
        send("error", error)
        send("end", "")
    }

    private func send(_ type: String, _ value: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: [type, value]),
              let json = String(data: data, encoding: .utf8) else { return }
        webView?.evaluateJavaScript("window.__nativeSpeech && window.__nativeSpeech(\(json))")
    }

    /// Injected before the page loads: a SpeechRecognition class that talks to this bridge.
    static let pageShim = """
    (function () {
      const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.speech;
      if (!handler) return;
      let active = null;
      class NativeSpeechRecognition {
        constructor() {
          this.continuous = false; this.interimResults = false; this.lang = navigator.language;
          this.onresult = null; this.onerror = null; this.onend = null;
        }
        start() { active = this; handler.postMessage({ cmd: 'start', lang: this.lang }); }
        stop() { if (active === this) active = null; handler.postMessage({ cmd: 'stop' }); }
        abort() { this.stop(); }
      }
      window.__nativeSpeech = function (msg) {
        const type = msg[0], value = msg[1], r = active;
        if (!r) return;
        if (type === 'result') r.onresult && r.onresult({ resultIndex: 0, results: [[{ transcript: value, confidence: 1 }]] });
        else if (type === 'error') r.onerror && r.onerror({ error: value });
        else if (type === 'end') { active = null; r.onend && r.onend(); }
      };
      window.SpeechRecognition = NativeSpeechRecognition;
      window.webkitSpeechRecognition = NativeSpeechRecognition;
    })();
    """
}
