import AVFoundation
import Speech

/// Listens to you read, using Apple's on-device speech recognition, and passes on what it hears.
///
/// Recognition runs in short sessions that end after a silence, a time limit or a hiccup (the camera
/// starting, a notification). Each time one ends another starts, waiting a little longer after each
/// failure so a lasting problem doesn't spin. Only a refusal (no permission) stops it.
final class SpeechListener {
    enum State { case off, waiting, live }

    /// Every word heard so far in the current session, normalised (lower case, letters and digits).
    var onWords: (([String]) -> Void)?
    var onState: ((State) -> Void)?
    var onHeard: (() -> Void)?
    var onDenied: (() -> Void)?
    var onStruggling: (() -> Void)?
    var onNewSession: (() -> Void)?     // a new session's words start again from nothing

    private(set) var active = false
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var generation = 0          // ignores callbacks from a session that has been stopped
    private var fails = 0
    private var retry: DispatchWorkItem?
    private var watchdog: Timer?
    private var lastHeard = Date()
    private var restartObserver: NSObjectProtocol?

    init() {
        // The mic restarted (its sound format may have changed): start a fresh session in the new format.
        restartObserver = NotificationCenter.default.addObserver(forName: Microphone.restarted, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.active else { return }
            self.endSession(); self.startSession()
        }
    }

    func start() {
        guard !active else { return }
        active = true
        fails = 0
        SFSpeechRecognizer.requestAuthorization { status in
            DispatchQueue.main.async {
                guard self.active else { return }
                guard status == .authorized else { return self.deny() }
                AVAudioApplication.requestRecordPermission { granted in
                    DispatchQueue.main.async {
                        guard self.active else { return }
                        granted ? self.begin() : self.deny()
                    }
                }
            }
        }
    }

    func stop() {
        active = false
        retry?.cancel(); retry = nil
        watchdog?.invalidate(); watchdog = nil
        endSession()
        onState?(.off)
    }

    private func deny() { stop(); onDenied?() }

    private func begin() {
        startSession()
        // A session can go quiet without ending (it stops sending words but never says so). If nothing has
        // come back for 12 seconds, start a fresh one: harmless if you were simply silent.
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, self.active, Date().timeIntervalSince(self.lastHeard) > 12 else { return }
            self.endSession(); self.startSession()
        }
    }

    private func startSession() {
        guard active else { return }
        retry?.cancel()
        lastHeard = Date()
        guard let recognizer = SFSpeechRecognizer(locale: .current) ?? SFSpeechRecognizer(), recognizer.isAvailable else {
            return sessionEnded(failed: true)   // busy for a moment: try again shortly
        }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        request = req
        do {
            // Shared with video recording, so both can use the mic at once.
            try Microphone.shared.add("speech") { [weak req] buffer in req?.append(buffer) }
        } catch {
            return sessionEnded(failed: true)
        }
        generation += 1
        let gen = generation
        onState?(.live)
        onNewSession?()
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self, gen == self.generation else { return }
                if let result {
                    self.fails = 0
                    self.lastHeard = Date()
                    self.onState?(.live)
                    self.onHeard?()
                    let words = result.bestTranscription.formattedString
                        .split(whereSeparator: \.isWhitespace).map { BuiltScript.norm(String($0)) }.filter { !$0.isEmpty }
                    self.onWords?(words)
                }
                if error != nil || result?.isFinal == true {
                    let failed = error.map { ($0 as NSError).code != 1110 && ($0 as NSError).code != 216 } ?? false   // 1110: no speech, 216: cancelled
                    self.endSession()
                    self.sessionEnded(failed: failed)
                }
            }
        }
    }

    private func endSession() {
        generation += 1
        Microphone.shared.remove("speech")
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
    }

    private func sessionEnded(failed: Bool) {
        guard active else { return }
        if failed { fails += 1 }
        onState?(.waiting)
        if fails == 4 { onStruggling?() }
        let wait = min(3, 0.15 * pow(2, Double(fails)))
        let work = DispatchWorkItem { [weak self] in self?.startSession() }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }
}
