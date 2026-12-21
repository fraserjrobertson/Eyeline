import AVFoundation
import Speech

/// Listens to you read, using Apple's on-device speech recognition, and passes on what it hears.
///
/// On iOS and macOS 26 and later it uses SpeechAnalyzer, Apple's newer recogniser made for long
/// talks: one session for the whole read, quicker words, and the script's unusual words as hints.
/// Older systems, or a device without it, use the original recogniser below.
///
/// The original recogniser runs in short sessions that end after a silence, a time limit or a hiccup (the camera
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
    private var analyzer: AnyObject?    // the SpeechAnalyzer session, when that is in use

    /// Words from the script worth telling the recogniser about: names, terms and long words.
    var hints: [String] = []

    /// Whether the newer recogniser is used. Off for now: in testing it sent words about once a
    /// second, in bursts, where the original sends each word within about half a second.
    static var useAnalyzer: Bool {
        guard UserDefaults.standard.bool(forKey: "listenAnalyzer") else { return false }
        if #available(iOS 26, macCatalyst 26, *) { return SpeechTranscriber.isAvailable }
        return false
    }

    init() {
        // The mic restarted (its sound format may have changed): start a fresh session in the new format.
        restartObserver = NotificationCenter.default.addObserver(forName: Microphone.restarted, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.active else { return }
            if self.analyzer != nil { return }   // it converts whatever format the mic gives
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
        if #available(iOS 26, macCatalyst 26, *), Self.useAnalyzer { return startAnalyzer() }
        Diag.log("listen: original recogniser")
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
        if #available(iOS 26, macCatalyst 26, *), let a = analyzer as? AnalyzerSession { a.stop(); analyzer = nil }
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
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if #available(iOS 26, macCatalyst 26, *), Self.useAnalyzer { self.startAnalyzer() } else { self.startSession() }
        }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }
}

// MARK: - SpeechAnalyzer (iOS and macOS 26+)

extension SpeechListener {
    @available(iOS 26, macCatalyst 26, *)
    fileprivate func startAnalyzer() {
        guard active else { return }
        retry?.cancel()
        generation += 1
        let gen = generation
        let session = AnalyzerSession()
        analyzer = session
        onState?(.waiting)
        session.onWords = { [weak self] words in
            guard let self, gen == self.generation else { return }
            self.fails = 0
            self.onState?(.live)
            self.onHeard?()
            self.onWords?(words)
        }
        session.onFreshStart = { [weak self] in
            guard let self, gen == self.generation else { return }
            self.onNewSession?()
        }
        session.onReady = { [weak self] in
            guard let self, gen == self.generation else { return }
            self.onState?(.live)
        }
        session.onEnded = { [weak self] error in
            guard let self, gen == self.generation else { return }
            Diag.log("listen: SpeechAnalyzer ended \(error.map { "\($0)" } ?? "")")
            self.endSession()
            self.sessionEnded(failed: error != nil)
        }
        session.start(hints: hints)
    }
}

/// One SpeechAnalyzer session: the mic's sound in, the words heard so far out.
@available(iOS 26, macCatalyst 26, *)
private final class AnalyzerSession {
    var onWords: (([String]) -> Void)?
    var onFreshStart: (() -> Void)?
    var onReady: (() -> Void)?
    var onEnded: ((Error?) -> Void)?

    private var task: Task<Void, Never>?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var analyzer: SpeechAnalyzer?
    private let feeder = Feeder()

    struct NoLanguage: Error {}
    struct NoFormat: Error {}

    func start(hints: [String]) {
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                var locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current)
                if locale == nil { locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-GB")) }
                guard let locale else { throw NoLanguage() }
                // Volatile results are quick guesses, replaced as more is heard; fast results trade a
                // little accuracy for less delay, which suits following along.
                let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                                    reportingOptions: [.volatileResults, .fastResults],
                                                    attributeOptions: [.audioTimeRange])
                if let download = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    Diag.log("listen: downloading speech model for \(locale.identifier)")
                    try await download.downloadAndInstall()
                }
                guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else { throw NoFormat() }
                let analyzer = SpeechAnalyzer(modules: [transcriber])
                self.analyzer = analyzer
                if !hints.isEmpty {
                    let context = AnalysisContext()
                    context.contextualStrings[.general] = hints
                    try? await analyzer.setContext(context)
                }
                try await analyzer.prepareToAnalyze(in: format)
                guard !Task.isCancelled else { return }

                let (stream, input) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingNewest(64))
                self.input = input
                feeder.target = format
                let feeder = self.feeder
                try Microphone.shared.add("speech") { buffer in
                    if let converted = feeder.convert(buffer) { input.yield(AnalyzerInput(buffer: converted)) }
                }
                try await analyzer.start(inputSequence: stream)
                Diag.log("listen: SpeechAnalyzer, \(locale.identifier), \(format.sampleRate) Hz, \(hints.count) hints")
                self.onReady?()
                self.onFreshStart?()

                // Finished stretches are kept; the latest guess is added after them until it is finished too.
                var final: [String] = []
                for try await result in transcriber.results {
                    if Task.isCancelled { break }
                    let words = String(result.text.characters)
                        .split(whereSeparator: \.isWhitespace).map { BuiltScript.norm(String($0)) }.filter { !$0.isEmpty }
                    if result.isFinal {
                        final += words
                        self.onWords?(final)
                        // Over a long read, start the running list afresh now and then to keep it short.
                        if final.count > 300 { final = []; self.onFreshStart?() }
                    } else {
                        self.onWords?(final + words)
                    }
                }
                if !Task.isCancelled { self.onEnded?(nil) }
            } catch {
                if !Task.isCancelled { self.onEnded?(error) }
            }
        }
    }

    func stop() {
        task?.cancel(); task = nil
        Microphone.shared.remove("speech")
        input?.finish(); input = nil
        if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
        analyzer = nil
    }
}

/// Converts the mic's sound to the format the recogniser wants. Used on the mic's own thread only.
private final class Feeder: @unchecked Sendable {
    var target: AVAudioFormat?
    private var converter: AVAudioConverter?

    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let target, buffer.frameLength > 0 else { return nil }
        if buffer.format == target { return buffer }
        if converter?.inputFormat != buffer.format || converter?.outputFormat != target {
            converter = AVAudioConverter(from: buffer.format, to: target)
        }
        guard let converter else { return nil }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var given = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true; status.pointee = .haveData; return buffer
        }
        return out.frameLength > 0 ? out : nil
    }
}
