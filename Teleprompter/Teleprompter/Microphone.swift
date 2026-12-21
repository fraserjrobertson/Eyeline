import AVFoundation

/// The one owner of the microphone. Listening and video recording both take their sound from here,
/// so they can run at the same time: two separate users of the mic cut each other off.
final class Microphone {
    static let shared = Microphone()
    /// Posted after the mic comes back from a stop. The sound may now be in a different format,
    /// which a listening session that is already running can't follow.
    static let restarted = Notification.Name("MicrophoneRestarted")

    private var engine = AVAudioEngine()
    private let lock = NSLock()
    private var listeners: [String: (AVAudioPCMBuffer, AVAudioTime) -> Void] = [:]
    private var observers: [NSObjectProtocol] = []
    private var watchdog: Timer?
    private var lastSound = Date()   // when the mic last sent anything (guarded by lock)
    private var lastStart = Date.distantPast
    private var remote = false       // sound comes from an iPhone (see RemoteMic) rather than this device's mic
    private var cleanUp = false      // Apple's voice processing, as FaceTime uses

    /// Whether sound is coming from an iPhone rather than this device's own mic.
    var isRemote: Bool { lock.lock(); defer { lock.unlock() }; return remote }

    /// Switches between this device's mic and sound from an iPhone. Main thread.
    func setRemote(_ on: Bool) {
        lock.lock(); let was = remote; remote = on; lock.unlock()
        guard on != was, wanted else { return }
        if on { stopEngine() } else { try? start() }
        NotificationCenter.default.post(name: Microphone.restarted, object: nil)   // a new format for Listen
    }

    /// Turns Apple's voice processing on or off: it takes out echo, background noise and hum, and lets
    /// you pick a mic mode (Voice Isolation, Wide Spectrum) in Control Center. Main thread.
    func setVoiceCleanUp(_ on: Bool) {
        guard on != cleanUp else { return }
        cleanUp = on
        if engine.isRunning, !isRemote { recover("voice clean-up \(on ? "on" : "off")", force: true) }
    }

    /// Whether voice processing is on in the running mic.
    var voiceCleanUpActive: Bool { engine.inputNode.isVoiceProcessingEnabled }

    /// Sound from an iPhone, passed on as if this device's mic had heard it.
    func feed(_ buffer: AVAudioPCMBuffer, _ when: AVAudioTime) {
        lock.lock(); lastSound = Date(); let handlers = remote ? Array(listeners.values) : []; lock.unlock()
        handlers.forEach { $0(buffer, when) }
    }

    /// Starts sending microphone sound to `handler` (on an audio thread), starting the mic if needed.
    func add(_ name: String, _ handler: @escaping (AVAudioPCMBuffer) -> Void) throws {
        try add(name, timed: { buffer, _ in handler(buffer) })
    }

    /// The same, with the time each piece of sound was heard, for lining it up with the camera.
    func add(_ name: String, timed handler: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void) throws {
        lock.lock(); listeners[name] = handler; let fromPhone = remote; lock.unlock()
        if !fromPhone && !engine.isRunning {
            do { try start() }
            catch is NotReady { lock.lock(); lastSound = Date(); lock.unlock(); watch() }   // try again shortly
            catch { remove(name); throw error }
        }
    }

    /// Stops sending sound to `name`; turns the mic off when nobody is left.
    func remove(_ name: String) {
        lock.lock(); listeners[name] = nil; let empty = listeners.isEmpty; lock.unlock()
        if empty { stopEngine() }
    }

    private var wanted: Bool { lock.lock(); defer { lock.unlock() }; return !listeners.isEmpty }

    private func start() throws {
        let session = AVAudioSession.sharedInstance()
        // Only change the sound setup when it isn't already right: each change makes iOS switch the
        // sound over, which stops the engine again and would keep restarting it in a loop.
        let options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .duckOthers]
        if session.category != .playAndRecord || !session.categoryOptions.contains(options) {
            try session.setCategory(.playAndRecord, mode: .default, options: options)
        }
        try session.setActive(true)
        lastStart = Date()
        // A fresh engine each time: an old one can keep the mic's previous format, which after the
        // sound has been switched over (or off and on) may be no format at all.
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        engine = AVAudioEngine()
        if cleanUp {
            do { try engine.inputNode.setVoiceProcessingEnabled(true) }
            catch { Diag.log("voice clean-up unavailable: \(error)") }
        }
        try installTap()
        engine.prepare()
        try engine.start()
        lock.lock(); lastSound = Date(); lock.unlock()
        let f = engine.inputNode.outputFormat(forBus: 0)
        Diag.log("mic started: \(Int(f.sampleRate)) Hz, \(f.channelCount) ch, \(session.currentRoute.inputs.first?.portName ?? "no input"), voice clean-up \(engine.inputNode.isVoiceProcessingEnabled ? "on" : "off")")
        watch()
    }

    struct NotReady: Error {}

    private func installTap() throws {
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        // While iOS is switching the sound over (the camera starting, a call ending) the mic can
        // briefly report no format at all. Tapping it then would crash the app, so wait for the
        // watchdog to try again a moment later.
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { Diag.log("mic not ready (no format)"); throw NotReady() }
        // Voice processing can hand over several channels (on a Mac, one per built-in mic). The voice
        // is in the first, so pass that on alone: recordings and Listen expect one or two channels.
        let mono = format.channelCount > 2 ? AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false) : nil
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, when in
            guard let self else { return }
            self.lock.lock(); self.lastSound = Date(); let handlers = Array(self.listeners.values); self.lock.unlock()
            var out = buffer
            if let mono, let first = buffer.floatChannelData?[0],
               let one = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength), let dest = one.floatChannelData?[0] {
                dest.update(from: first, count: Int(buffer.frameLength))
                one.frameLength = buffer.frameLength
                out = one
            }
            handlers.forEach { $0(out, when) }
        }
    }

    /// iOS can stop the mic without much warning: the camera starting, headphones, a phone call,
    /// Siri, another app taking the sound. Restart it whenever that happens, and check every
    /// second that sound is still arriving, in case the stop came with no notice at all.
    private func watch() {
        if observers.isEmpty {
            let nc = NotificationCenter.default
            // Only this engine's changes count. Starting an engine can itself report a change, and
            // treating that as a stop restarted the mic over and over, so it barely recorded anything.
            observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] note in
                guard let self, (note.object as AnyObject?) === self.engine else { return }
                if !self.engine.isRunning { self.recover("sound setup changed") }
            })
            observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
                self?.recover("media services reset", force: true)
            })
            observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
                if type == .ended { self?.recover("interruption ended") }   // e.g. after a call: pick up again
            })
        }
        if watchdog == nil {
            watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                guard let self, self.wanted, !self.isRemote else { return }
                self.lock.lock(); let quiet = Date().timeIntervalSince(self.lastSound); self.lock.unlock()
                if !self.engine.isRunning { self.recover("engine stopped") }
                else if quiet > 2 { self.recover("no sound for \(Int(quiet)) s") }
            }
        }
    }

    private func recover(_ why: String, force: Bool = false) {
        guard wanted, !isRemote else { return }
        // Give a fresh start a moment to settle before judging it.
        if !force, Date().timeIntervalSince(lastStart) < 1.5 { return }
        Diag.log("mic restart: \(why)")
        engine.stop()
        do { try start(); NotificationCenter.default.post(name: Microphone.restarted, object: nil) }
        catch { lock.lock(); lastSound = Date(); lock.unlock() }   // the watchdog tries again shortly
    }

    private func stopEngine() {
        watchdog?.invalidate(); watchdog = nil
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
