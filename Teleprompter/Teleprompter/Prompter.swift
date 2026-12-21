import AVKit
import Observation
import SwiftUI
import UIKit

/// The teleprompter itself: the script, playback, Listen, recording and the camera.
/// The screens show its state and call into it; the text is drawn by `canvas`.
@Observable
final class Prompter {
    static let shared = Prompter()

    enum Sheet { case peek, compact, full }
    enum Recording { case off, recording, paused }

    var settings = PrompterSettings.load() {
        didSet { if settings != oldValue { settings.save(); settingsChanged(from: oldValue) } }
    }
    var script = UserDefaults.standard.string(forKey: "script") ?? "" {
        didSet { UserDefaults.standard.set(script, forKey: "script") }
    }

    private(set) var running = false             // the prompter is showing (rather than the script editor)
    private(set) var playing = false { didSet { reportToRemote() } }
    private(set) var countdown: Int? { didSet { reportToRemote() } }
    private(set) var micState = SpeechListener.State.off
    private(set) var heard = 0                     // goes up each time Listen hears something
    private(set) var recording = Recording.off { didSet { reportToRemote() } }
    private(set) var recSeconds = 0 { didSet { reportToRemote() } }
    private(set) var cameraOn = false { didSet { updateButtons(); warmMic() } }
    private(set) var cameras: [(id: String, name: String)] = []
    private(set) var toastText: String?
    private(set) var status = ""
    private(set) var sections: [ScriptSection] = []
    private(set) var hasModes = false              // the script marks on-camera and voiceover parts
    private(set) var displayConnected = false
    var sheet = Sheet.compact

    var listening: Bool { settings.mode == .listen }

    @ObservationIgnored let canvas = PrompterCanvas()
    @ObservationIgnored private var displayCanvas: PrompterCanvas?
    @ObservationIgnored private var built: BuiltScript?
    @ObservationIgnored private let listener = SpeechListener()
    @ObservationIgnored private let recorder = Recorder()
    @ObservationIgnored private var cursor = 0                // Listen: words read so far
    @ObservationIgnored private var commandsDone = 0
    @ObservationIgnored private var resumeAt: Int?            // where to pick up after editing (source offset)
    @ObservationIgnored private var countdownTimer: Timer?
    @ObservationIgnored private var recTimer: Timer?
    @ObservationIgnored private var hideWork: DispatchWorkItem?
    @ObservationIgnored private var toastWork: DispatchWorkItem?
    @ObservationIgnored private var statusTimer: Timer?

    private init() {
        canvas.onTap = { [weak self] in self?.tapped() }
        canvas.onSwipe = { [weak self] dir in self?.swiped(dir) }
        canvas.onPinch = { [weak self] state, scale in
            guard let self, state == .ended else { return }
            self.setSize(self.settings.size * scale)
        }
        canvas.onReachedEnd = { [weak self] in self?.pause() }
        addButtons()
        canvas.onTick = { [weak self] in self?.syncDisplay() }
        canvas.map.onTapWord = { [weak self] word in
            guard let self else { return }
            self.go(toWord: word)
            Haptics.play("light")
        }
        listener.onWords = { [weak self] words in self?.heardWords(words) }
        listener.onState = { [weak self] state in self?.micState = state }
        listener.onHeard = { [weak self] in self?.heard += 1 }
        listener.onNewSession = { [weak self] in self?.commandsDone = 0 }
        listener.onDenied = { [weak self] in
            self?.toast("Microphone or speech access is turned off in Settings")
            self?.pause()
        }
        listener.onStruggling = { [weak self] in self?.toast("Listening keeps dropping. Still trying") }
        recorder.onToast = { [weak self] text in self?.toast(text) }
        RemoteMicReceiver.shared.onChange = { [weak self] phone in
            guard let self else { return }
            self.toast(phone.map { self.settings.phoneSound ? "\($0) connected as remote and mic" : "\($0) connected as remote" }
                       ?? "iPhone disconnected")
        }
        RemoteMicReceiver.shared.onCommand = { [weak self] name in
            guard let self else { return }
            switch name {
            case "play": self.toggle()
            case "restart": self.restart()
            case "record": self.toggleRecording()
            case "stop": if self.recording != .off { self.stopRecording() }
            default: break
            }
        }
        usePhoneMic()
        Microphone.shared.setVoiceCleanUp(settings.voiceCleanUp)
        recorder.presenter = {
            var top = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.rootViewController
            while let next = top?.presentedViewController { top = next }
            return top
        }
        statusTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.updateStatus() }
        applyOrientation()
    }

    // MARK: Start and edit

    func start() {
        build(keepWord: nil)
        running = true
        if settings.smart, let s = built?.summary, !s.isEmpty { toast(s) }
        restart()
        // Back from editing: pick up at the same words
        if let at = resumeAt, let words = built?.words, let i = words.firstIndex(where: { $0.source >= at }) {
            canvas.scrollToWord(i)
            toast("Picked up where you left off")
        }
        resumeAt = nil
        sheet = .compact
        applyOrientation()
    }

    func edit() {
        let i = canvas.wordAtGuide()
        resumeAt = canvas.offset > 0 ? built?.words[safe: i]?.source : nil
        pause()
        if cameraOn { setCamera(false) }
        running = false
        displayCanvas?.load(BuiltScript("", settings: displaySettings(), centred: false), settings: displaySettings(), keepWord: nil)
    }

    func importFile(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            script = try ScriptImport.text(from: url)
            resumeAt = nil
            toast("Opened " + url.lastPathComponent)
        } catch {
            toast(error.localizedDescription)
        }
    }

    /// The script's names, terms and long words, to help the recogniser expect them.
    private static func hints(_ b: BuiltScript) -> [String] {
        let text = b.text.string as NSString
        var seen = Set<String>(), out: [String] = []
        for (i, w) in b.words.enumerated() {
            let word = text.substring(with: w.range).trimmingCharacters(in: .punctuationCharacters)
            let first = i == 0 || b.words[i - 1].endsSentence
            let named = !first && word.first?.isUppercase == true
            let special = word.contains(where: { $0.isNumber }) || word.dropFirst().contains(where: { $0.isUppercase })
            guard named || special || word.count >= 9, seen.insert(word.lowercased()).inserted else { continue }
            out.append(word)
            if out.count == 100 { break }
        }
        return out
    }

    private func build(keepWord: Int?) {
        // Eye contact uses a narrow column by the camera, so the text is a little smaller to fit a few words a line
        var shown = settings
        if settings.eyeContact { shown.size = settings.size * 0.7 }
        let b = BuiltScript(script, settings: shown, centred: settings.eyeContact)
        built = b
        listener.hints = Self.hints(b)
        sections = b.sections
        hasModes = b.hasModes
        canvas.load(b, settings: shown, keepWord: keepWord)
        if settings.eyeContact {
            // The map: the same script, small and plain, with labels kept readable
            var m = settings
            m.size = 15; m.lineSpacing = 1.35; m.eyeContact = false; m.width = 100
            canvas.map.load(BuiltScript(script, settings: m, centred: false, labelFloor: 11), settings: m, keepWord: nil)
        }
        cursor = min(cursor, b.words.count)
        canvas.setRead(listening && playing ? cursor : 0)
        buildDisplay()
    }

    private func settingsChanged(from old: PrompterSettings) {
        var s = settings, o = old
        // Changes that only move things, rather than re-draw the text
        s.speed = 0; o.speed = 0; s.countdown = 0; o.countdown = 0
        s.mirror = false; o.mirror = false; s.flip = false; o.flip = false
        s.orientation = .auto; o.orientation = .auto; s.cameraID = ""; o.cameraID = ""; s.cameraShown = true; o.cameraShown = true
        s.mode = .scroll; o.mode = .scroll; s.externalMirror = false; o.externalMirror = false
        s.soundTiming = 0; o.soundTiming = 0; s.phoneMic = false; o.phoneMic = false
        s.voiceCleanUp = false; o.voiceCleanUp = false; s.hardwareButtons = false; o.hardwareButtons = false
        if running && s != o { build(keepWord: canvas.wordAtGuide()) }
        if settings.speed != old.speed, playing, !listening { canvas.speed = CGFloat(settings.speed) * 12 }
        if settings.orientation != old.orientation { applyOrientation() }
        if settings.cameraShown != old.cameraShown { CameraController.shared.setShown(settings.cameraShown) }
        if settings.externalMirror != old.externalMirror { buildDisplay() }
        if settings.phoneMic != old.phoneMic || settings.phoneSound != old.phoneSound { usePhoneMic() }
        if settings.hardwareButtons != old.hardwareButtons { updateButtons() }
        if settings.voiceCleanUp != old.voiceCleanUp { Microphone.shared.setVoiceCleanUp(settings.voiceCleanUp); warmMic() }
    }

    /// Tells a connected iPhone remote what's happening, so its buttons match.
    private func reportToRemote() {
        guard Self.canUsePhoneMic else { return }
        RemoteMicReceiver.shared.status = RemoteStatus(playing: playing || countdown != nil,
                                                       recording: recording == .off ? 0 : recording == .recording ? 1 : 2,
                                                       seconds: recSeconds)
    }

    /// Mac or iPad: take sound from an iPhone running the app as a mic, when that's turned on.
    static let canUsePhoneMic = UIDevice.current.userInterfaceIdiom != .phone
    private func usePhoneMic() {
        RemoteMicReceiver.shared.useSound = settings.phoneSound
        RemoteMicReceiver.shared.set(on: settings.phoneMic && Self.canUsePhoneMic)
    }

    // MARK: Playing

    func toggle() { (playing || countdown != nil) ? pause() : play() }

    func play() {
        guard running else { return }
        if settings.countdown > 0 { runCountdown(settings.countdown) } else { begin() }
    }

    private func begin() {
        playing = true
        if listening {
            cursor = canvas.wordAtGuide()
            canvas.setRead(cursor)
            listener.start()
            toast("Listening… start reading")
        } else {
            canvas.speed = CGFloat(settings.speed) * 12
        }
        scheduleHide()
    }

    private func runCountdown(_ n: Int) {
        countdown = n
        countdownTimer?.invalidate()
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
            guard let self, let c = self.countdown else { return t.invalidate() }
            if c > 1 { self.countdown = c - 1; return }
            t.invalidate()
            self.countdown = nil
            Haptics.play("light")
            self.begin()
        }
    }

    func pause() {
        countdownTimer?.invalidate(); countdown = nil
        playing = false
        canvas.speed = 0
        canvas.target = nil
        listener.stop()
        showControls()
    }

    func restart() {
        pause()
        canvas.offset = 0
        setCursor(0, scroll: false)
    }

    func nudge(_ points: CGFloat) { canvas.target = nil; canvas.offset += points }

    func setSpeed(_ v: Double) { settings.speed = min(20, max(1, v.rounded())) }
    func setSize(_ v: Double) { settings.size = min(140, max(20, v.rounded())) }

    func setMode(_ m: MoveMode) {
        guard m != settings.mode else { return }
        let was = playing
        pause()
        settings.mode = m
        canvas.setRead(0)
        if was { play() }
    }

    // MARK: Touch

    private func tapped() {
        // A tap mid-take shouldn't stop anything: while listening or recording it only shows the controls
        if listening || recording != .off { showControls() } else { toggle() }
    }

    private func swiped(_ dir: Int) {
        guard !listening else { return }
        setSpeed(settings.speed + Double(dir))
        toast("Speed \(Int(settings.speed))")
    }

    // MARK: Controls sheet

    func showControls() {
        if sheet == .peek { withAnimation(.snappy) { sheet = .compact } }
        scheduleHide()
    }

    /// While playing, tuck the controls away after a moment so they don't cover the script.
    func scheduleHide() {
        hideWork?.cancel()
        guard playing else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.playing, self.sheet == .compact else { return }
            withAnimation(.snappy) { self.sheet = .peek }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    // MARK: Listen

    /// Words Listen shows ahead of what it has recognised, as you've already said them by the time
    /// they come back. It stops at the end of a sentence, where you're likely to pause.
    private static let lead = 2

    private func setCursor(_ c: Int, scroll: Bool = true) {
        cursor = c
        var shown = c
        if scroll, let words = built?.words, c > 0 {
            while shown < min(c + Self.lead, words.count) && !words[shown - 1].endsSentence { shown += 1 }
        }
        canvas.setRead(listening ? shown : 0)
        if scroll && shown > 0 { canvas.follow(canvas.listenOffset(forWord: shown - 1)) }
    }

    private func heardWords(_ all: [String]) {
        guard let words = built?.words, !words.isEmpty, playing, listening else { return }
        if voiceCommand(all) { return }
        let said = Array(all.suffix(4))
        guard !said.isEmpty else { return }
        // Look a little behind and a good way ahead of where we were for the last few words said
        var best = -1, bestScore = 0
        let from = max(0, cursor - 3), to = min(words.count - 1, cursor + 25)
        if from <= to {
            for i in from...to {
                var s = 0
                for k in 0..<said.count where i - k >= 0 {
                    if words[i - k].norm == said[said.count - 1 - k] { s += k == 0 ? 2 : 1 }
                }
                if s > bestScore { bestScore = s; best = i }
            }
        }
        if best >= 0 && bestScore >= (said.count == 1 ? 2 : 3) {
            if best + 1 != cursor { setCursor(best + 1) }
            return
        }
        // Not near where we were: you may have skipped ahead, scrolled, or the last few words were
        // misheard. Look through the whole script for the last four words said, all in a row.
        guard said.count == 4, words.count >= 4 else { return }
        var hits: [Int] = []
        for i in 3..<words.count where words[i].norm == said[3] && words[i - 1].norm == said[2] &&
            words[i - 2].norm == said[1] && words[i - 3].norm == said[0] { hits.append(i) }
        guard let near = hits.min(by: { abs($0 - cursor) < abs($1 - cursor) }) else { return }   // a phrase used twice: the nearer one
        setCursor(near + 1)
    }

    // Spoken commands: "prompter" followed by a command word. Each listening session's transcript
    // keeps growing, so count the wake words already acted on and only act on new ones.
    private static let wake: Set<String> = ["prompter", "teleprompter", "promptor"]
    private static let commands = ["back": "back", "again": "back", "restart": "restart", "top": "restart", "beginning": "restart",
                                   "next": "next", "skip": "next", "previous": "prev", "last": "prev", "stop": "stop", "pause": "stop",
                                   "bigger": "bigger", "larger": "bigger", "smaller": "smaller"]

    private func voiceCommand(_ all: [String]) -> Bool {
        var busy = false, k = 0
        for i in all.indices where Self.wake.contains(all[i]) {
            k += 1
            if k <= commandsDone { continue }
            let next = all[(i + 1)..<min(all.count, i + 3)]
            if let cmd = next.compactMap({ Self.commands[$0] }).first { commandsDone = k; busy = true; run(cmd) }
            else if all.count - i > 3 { commandsDone = k }   // no command followed: just a word in the script
            else { busy = true }                            // wait for the command word
        }
        return busy
    }

    private func run(_ cmd: String) {
        Haptics.play("light")   // confirms a spoken command was heard
        switch cmd {
        case "back":
            var s = sentenceStart(max(0, cursor - 1))
            if cursor - s < 3 { s = sentenceStart(max(0, s - 1)) }   // just started this one: go to the one before
            go(toWord: s); toast("Back a sentence")
        case "restart": go(toWord: 0); toast("Back to the start")
        case "next", "prev":
            let i = sectionAtGuide() + (cmd == "next" ? 1 : -1)
            if sections.isEmpty { toast("No sections in this script") }
            else if i < 0 { go(toWord: 0); toast("Back to the start") }
            else if i >= sections.count { toast("That’s the last section") }
            else { jump(toSection: i) }
        case "bigger": setSize(settings.size * 1.15)
        case "smaller": setSize(settings.size / 1.15)
        case "stop": pause(); toast("Stopped listening")
        default: break
        }
    }

    private func sentenceStart(_ i: Int) -> Int {
        guard let words = built?.words else { return 0 }
        var i = i
        while i > 0 && !words[i - 1].endsSentence { i -= 1 }
        return i
    }

    private func go(toWord i: Int) {
        canvas.scrollToWord(i)
        setCursor(i, scroll: false)
    }

    // MARK: Sections

    func jump(toSection i: Int) {
        guard sections.indices.contains(i), let words = built?.words else { return }
        let s = sections[i]
        canvas.target = nil
        canvas.offset = canvas.offset(forChar: s.char)
        setCursor(words.firstIndex { $0.range.location >= s.char } ?? words.count, scroll: false)
        toast(s.title)
    }

    private func sectionAtGuide() -> Int {
        var found = -1
        for (n, s) in sections.enumerated() where canvas.offset(forChar: s.char) <= canvas.offset + 5 { found = n }
        return found
    }

    // MARK: Status

    private func updateStatus() {
        guard running, let words = built?.words, !words.isEmpty else { status = ""; return }
        if listening { status = "\(words.count - cursor) words left"; return }
        let perSecond = CGFloat(settings.speed) * 12
        let wpm = Int((CGFloat(words.count) / canvas.spokenHeight() * perSecond * 60).rounded())
        let left = max(0, Int(((canvas.maxOffset - canvas.offset) / perSecond).rounded()))
        status = "≈\(wpm) wpm · \(left / 60):" + String(format: "%02d", left % 60) + " left"
    }

    // MARK: Camera and recording

    func setCamera(_ on: Bool) {
        if !on {
            if recording != .off { stopRecording() }   // finish and save first, while the camera is still running
            CameraController.shared.close()
            cameraOn = false
            return
        }
        Task { @MainActor in _ = await openCamera() }
    }

    @MainActor private func openCamera() async -> Bool {
        do {
            let info = try await CameraController.shared.open(id: settings.cameraID)
            cameras = info.cameras
            cameraOn = true
            CameraController.shared.setShown(settings.cameraShown)
            return true
        } catch {
            cameraOn = false
            toast(error.localizedDescription)
            return false
        }
    }

    func chooseCamera(_ id: String) {
        guard recording == .off else { return toast("Stop recording to switch camera") }
        settings.cameraID = id
        if cameraOn { Task { @MainActor in _ = await openCamera() } }
        else { toast("Camera chosen. Turn Camera on to use it") }
    }

    func toggleRecording() {
        switch recording {
        case .off:
            Task { @MainActor in
                if !cameraOn { guard await openCamera() else { return } }
                recorder.start()
                recording = .recording
                recSeconds = 0
                recTimer?.invalidate()
                recTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                    if self?.recording == .recording { self?.recSeconds += 1 }
                }
                Haptics.play("medium")
                if !playing && countdown == nil { play() }   // starts scrolling or listening, whichever is chosen
            }
        case .recording:
            recorder.pause(); recording = .paused
            pause()
            Haptics.play("light"); toast("Recording paused")
        case .paused:
            recorder.resume(); recording = .recording
            Haptics.play("light")
            if !playing && countdown == nil { play() }
            if !listening { toast("Recording") }
        }
    }

    /// Voice clean-up takes about a second to start, which left the start of each take silent. With
    /// it on, run the mic whenever the camera is open, so it's ready before Record is pressed.
    private func warmMic() {
        if cameraOn && settings.voiceCleanUp {
            try? Microphone.shared.add("warm") { _ in }
        } else {
            Microphone.shared.remove("warm")
        }
    }

    // MARK: Hardware buttons

    /// The Camera Control button, the volume buttons and an AirPods stem press, as in the Camera app:
    /// Camera Control, volume down or AirPods start recording and, pressed again, stop and save it;
    /// volume up plays and pauses the text. iOS sends these only while the camera is on.
    @ObservationIgnored private var buttons: AnyObject?

    private func addButtons() {
        #if !targetEnvironment(macCatalyst)
        guard #available(iOS 17.2, *) else { return }
        let interaction = AVCaptureEventInteraction(primary: { [weak self] event in
            guard event.phase == .ended, let self else { return }
            Diag.log("button: record")
            self.recording == .off ? self.toggleRecording() : self.stopRecording()
        }, secondary: { [weak self] event in
            guard event.phase == .ended, let self else { return }
            Diag.log("button: play/pause")
            self.toggle()
        })
        canvas.addInteraction(interaction)
        buttons = interaction
        updateButtons()
        #endif
    }

    /// Off when the camera is off or the setting is off, so the volume buttons change the volume again.
    private func updateButtons() {
        #if !targetEnvironment(macCatalyst)
        if #available(iOS 17.2, *) { (buttons as? AVCaptureEventInteraction)?.isEnabled = cameraOn && settings.hardwareButtons }
        #endif
    }

    func stopRecording() {
        guard recording != .off else { return }
        recTimer?.invalidate()
        recorder.soundShift = settings.soundTiming / 1000
        recorder.stop()
        recording = .off
        pause()
        Haptics.play("medium")
        toast("Saving video…")
    }

    /// The app went into the background: stop moving and pause any recording.
    func backgrounded() {
        if playing || countdown != nil { pause() }
        if recording == .recording { recorder.pause(); recording = .paused }
    }

    // MARK: Orientation

    private func applyOrientation() {
        let mask: UIInterfaceOrientationMask
        switch settings.orientation {
        case .portrait: mask = .portrait
        case .landscape: mask = .landscape
        case .auto: mask = AppDelegate.autoRotate
        }
        AppDelegate.orientationMask = mask
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.session.role == .windowApplication }) else { return }
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
    }

    // MARK: External display

    func attachDisplay(_ c: PrompterCanvas) {
        c.isDisplay = true
        displayCanvas = c
        displayConnected = true
        buildDisplay()
        toast("External display connected")
    }

    func detachDisplay() {
        displayCanvas = nil
        displayConnected = false
        toast("External display disconnected")
    }

    /// The display shows the script alone, at the same share of its width as on the phone, kept on the same words.
    private func displaySettings() -> PrompterSettings {
        var s = settings
        let phone = max(1, canvas.bounds.width), wide = displayCanvas?.bounds.width ?? phone
        s.size = settings.size * Double(wide / phone)
        s.eyeContact = false
        s.readingLine = .top
        return s
    }

    private func buildDisplay() {
        guard let d = displayCanvas else { return }
        let s = displaySettings()
        d.transform = settings.externalMirror ? CGAffineTransform(scaleX: -1, y: 1) : .identity
        d.load(BuiltScript(running ? script : "", settings: s, centred: false), settings: s, keepWord: nil)
    }

    private func syncDisplay() {
        guard let d = displayCanvas, running else { return }
        let p = canvas.readingPoint()
        d.show(word: p.word, fraction: p.fraction)
        d.setRead(canvas.readCount)
    }

    // MARK: Messages

    func toast(_ text: String) {
        toastText = text
        UIAccessibility.post(notification: .announcement, argument: text)
        toastWork?.cancel()
        let work = DispatchWorkItem { [weak self] in withAnimation { self?.toastText = nil } }
        toastWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: work)
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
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
