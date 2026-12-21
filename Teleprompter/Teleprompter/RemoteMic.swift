import AVFoundation
import MultipeerConnectivity
import Observation
import SwiftUI

/// Your iPhone as the remote and microphone for the app on a Mac (or iPad). The phone sends its
/// sound over Wi-Fi or Bluetooth, which the Mac can use for Listen and recordings in place of its
/// own mic, and its buttons play, pause and record. The Mac sends back what it's doing.
///
/// Each piece of sound carries the time the phone heard it. The Mac works out the difference between
/// the two clocks from the quickest pieces to arrive, so recordings stay in step with the camera
/// even when the network is slow for a moment.
enum RemoteMicLink {
    /// This device's name as the other one shows it. iOS gives apps only "iPhone" or "iPad",
    /// and a Mac app is told it's an iPad, so on a Mac use the computer's own name.
    static let deviceName: String = {
        var name = UIDevice.current.name
        #if targetEnvironment(macCatalyst)
        typealias CopyName = @convention(c) (UnsafeRawPointer?, UnsafeMutablePointer<UInt32>?) -> Unmanaged<CFString>?
        if let lib = dlopen("/System/Library/Frameworks/SystemConfiguration.framework/SystemConfiguration", RTLD_LAZY),
           let symbol = dlsym(lib, "SCDynamicStoreCopyComputerName"),
           let found = unsafeBitCast(symbol, to: CopyName.self)(nil, nil)?.takeRetainedValue() as String?, !found.isEmpty {
            name = found
        } else {
            var host = ProcessInfo.processInfo.hostName
            if host.hasSuffix(".local") { host.removeLast(6) }
            name = host.isEmpty ? "Mac" : host.replacingOccurrences(of: "-", with: " ")
        }
        #endif
        // A peer's name may be at most 63 bytes.
        while name.utf8.count > 63 { name.removeLast() }
        return name
    }()

    static let service = "tp-mic"
    static let rate = 48_000.0
    static let wire = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: true)!
    static let local = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
    static let header = 13   // kind (UInt8), heard-at time (Float64) and a running number (UInt32)
    // The first byte of every message says what it is
    static let sound: UInt8 = 0, command: UInt8 = 1, status: UInt8 = 2
}

/// What the Mac is doing, sent to the phone so its buttons show it.
struct RemoteStatus: Codable, Equatable {
    var playing = false
    var recording = 0          // 0 off, 1 recording, 2 paused
    var seconds = 0            // recording time
    var wantsSound = true      // the Mac is using the phone's mic
}

extension RemoteMicLink {
    static func message(_ kind: UInt8, _ body: Data) -> Data { var d = Data([kind]); d.append(body); return d }
    static func now() -> Double { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }
}

// MARK: - The phone: sends its mic

@Observable
final class RemoteMicSender: NSObject, MCSessionDelegate, MCNearbyServiceBrowserDelegate {
    /// One for the whole app. A SwiftUI screen can be rebuilt at any moment, and a sender made by
    /// the screen could be thrown away while a connection message for it was still on its way.
    static let shared = RemoteMicSender()
    enum State: Equatable { case off, looking, connected(String), noMic }
    private(set) var state = State.off
    private(set) var level: Float = 0                 // 0–1, for the meter
    private(set) var status = RemoteStatus()

    @ObservationIgnored private let me = MCPeerID(displayName: RemoteMicLink.deviceName)
    @ObservationIgnored private var session: MCSession?
    @ObservationIgnored private var browser: MCNearbyServiceBrowser?
    @ObservationIgnored private var retry: DispatchWorkItem?
    @ObservationIgnored private var converter: AVAudioConverter?
    @ObservationIgnored private var seq: UInt32 = 0
    @ObservationIgnored private var delay = 0.0
    @ObservationIgnored private var lastLevel = 0.0

    func start() {
        guard state == .off else { return }
        let s = MCSession(peer: me, securityIdentity: nil, encryptionPreference: .required)
        s.delegate = self
        session = s
        look()
        state = .looking
        AVAudioApplication.requestRecordPermission { ok in
            DispatchQueue.main.async {
                guard self.state != .off else { return }
                guard ok else { self.state = .noMic; return }
                do {
                    try Microphone.shared.add("remote", timed: { [weak self] buffer, when in self?.send(buffer, when) })
                    self.delay = AVAudioSession.sharedInstance().inputLatency
                } catch { self.state = .noMic }
            }
        }
    }

    /// Starts a fresh search for the Mac. A browser that is stopped and started again at once
    /// crashes inside MultipeerConnectivity, so each search gets a new one.
    private func look() {
        browser?.delegate = nil
        browser?.stopBrowsingForPeers()
        let b = MCNearbyServiceBrowser(peer: me, serviceType: RemoteMicLink.service)
        b.delegate = self
        b.startBrowsingForPeers()
        browser = b
    }

    func stop() {
        guard state != .off else { return }
        Microphone.shared.remove("remote")
        retry?.cancel(); retry = nil
        browser?.delegate = nil; browser?.stopBrowsingForPeers(); browser = nil
        session?.delegate = nil; session?.disconnect(); session = nil
        state = .off; level = 0
    }

    /// Called on the mic's own thread for each piece of sound.
    private func send(_ buffer: AVAudioPCMBuffer, _ when: AVAudioTime) {
        guard let session, !session.connectedPeers.isEmpty, buffer.frameLength > 0, status.wantsSound else { return }
        let wire = RemoteMicLink.wire
        if converter?.inputFormat != buffer.format { converter = AVAudioConverter(from: buffer.format, to: wire) }
        guard let converter else { return }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * wire.sampleRate / buffer.format.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: wire, frameCapacity: capacity) else { return }
        var given = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true; status.pointee = .haveData; return buffer
        }
        guard out.frameLength > 0, let samples = out.int16ChannelData?[0] else { return }

        let heard = (when.isHostTimeValid ? AVAudioTime.seconds(forHostTime: when.hostTime)
                     : RemoteMicLink.now() - Double(buffer.frameLength) / buffer.format.sampleRate) - delay
        let n = Int(out.frameLength)
        var data = Data(capacity: RemoteMicLink.header + n * 2)
        data.append(RemoteMicLink.sound)
        withUnsafeBytes(of: heard.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: seq.littleEndian) { data.append(contentsOf: $0) }
        seq &+= 1
        data.append(UnsafeBufferPointer(start: samples, count: n))
        try? session.send(data, toPeers: session.connectedPeers, with: .reliable)

        // The meter, ten times a second
        let t = RemoteMicLink.now()
        if t - lastLevel > 0.1 {
            lastLevel = t
            var peak: Int32 = 0
            for i in 0..<n { peak = max(peak, abs(Int32(samples[i]))) }
            let l = min(1, Float(peak) / 20_000)
            DispatchQueue.main.async { [weak self] in self?.level = l }
        }
    }

    /// Asks the Mac to play or pause ("play"), go back to the start ("restart"), record or pause
    /// recording ("record"), or stop recording ("stop").
    func command(_ name: String) {
        guard let session, !session.connectedPeers.isEmpty else { return }
        try? session.send(RemoteMicLink.message(RemoteMicLink.command, Data(name.utf8)), toPeers: session.connectedPeers, with: .reliable)
    }

    // Find the Mac and connect to it
    func browser(_ browser: MCNearbyServiceBrowser, foundPeer peer: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        guard let session, session.connectedPeers.isEmpty else { return }
        browser.invitePeer(peer, to: session, withContext: nil, timeout: 15)
    }
    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peer: MCPeerID) {}

    func session(_ session: MCSession, peer: MCPeerID, didChange change: MCSessionState) {
        DispatchQueue.main.async { [weak self] in
            guard let self, session === self.session else { return }
            switch change {
            case .connected:
                self.state = .connected(peer.displayName)
            case .notConnected where session.connectedPeers.isEmpty:
                if case .connected = self.state { self.state = .looking }
                // Look again after a moment, so the Mac is found when it comes back
                self.retry?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.state != .off, self.session?.connectedPeers.isEmpty == true else { return }
                    self.look()
                }
                self.retry = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
            default: break
            }
        }
    }
    func session(_ session: MCSession, didReceive data: Data, fromPeer peer: MCPeerID) {
        guard data.first == RemoteMicLink.status,
              let s = try? JSONDecoder().decode(RemoteStatus.self, from: data.dropFirst()) else { return }
        DispatchQueue.main.async { [weak self] in self?.status = s; if !s.wantsSound { self?.level = 0 } }
    }
    func session(_ session: MCSession, didReceive stream: InputStream, withName name: String, fromPeer peer: MCPeerID) {}
    func session(_ session: MCSession, didStartReceivingResourceWithName name: String, fromPeer peer: MCPeerID, with progress: Progress) {}
    func session(_ session: MCSession, didFinishReceivingResourceWithName name: String, fromPeer peer: MCPeerID, at url: URL?, withError error: Error?) {}
}

// MARK: - The Mac: uses the phone's sound

@Observable
final class RemoteMicReceiver: NSObject, MCSessionDelegate, MCNearbyServiceAdvertiserDelegate {
    static let shared = RemoteMicReceiver()
    private(set) var on = false
    private(set) var phone: String?                   // the phone sending sound, when one is

    @ObservationIgnored var onChange: ((String?) -> Void)?
    @ObservationIgnored var onCommand: ((String) -> Void)?
    /// Whether to use the phone's sound, or only its buttons.
    @ObservationIgnored var useSound = true { didSet { if useSound != oldValue { applySound(); report() } } }
    /// What this device is doing, for the phone's buttons.
    @ObservationIgnored var status = RemoteStatus() { didSet { if status != oldValue { report() } } }
    @ObservationIgnored private let me = MCPeerID(displayName: RemoteMicLink.deviceName)
    @ObservationIgnored private var session: MCSession?
    @ObservationIgnored private var advertiser: MCNearbyServiceAdvertiser?
    @ObservationIgnored private var clock = Double.infinity   // Mac time minus phone time, at its quickest

    func set(on wanted: Bool) {
        guard wanted != on else { return }
        on = wanted
        if wanted {
            let s = MCSession(peer: me, securityIdentity: nil, encryptionPreference: .required)
            s.delegate = self
            session = s
            let a = MCNearbyServiceAdvertiser(peer: me, discoveryInfo: nil, serviceType: RemoteMicLink.service)
            a.delegate = self
            a.startAdvertisingPeer()
            advertiser = a
        } else {
            advertiser?.stopAdvertisingPeer(); advertiser = nil
            session?.disconnect(); session = nil
            connected(nil)
        }
    }

    private func connected(_ name: String?) {
        guard name != phone else { return }
        phone = name
        clock = .infinity
        applySound()
        report()
        Diag.log(name.map { "phone mic connected: \($0)" } ?? "phone mic disconnected")
        onChange?(name)
    }

    private func applySound() { Microphone.shared.setRemote(phone != nil && useSound) }

    private func report() {
        guard let session, !session.connectedPeers.isEmpty else { return }
        var s = status; s.wantsSound = useSound
        guard let body = try? JSONEncoder().encode(s) else { return }
        try? session.send(RemoteMicLink.message(RemoteMicLink.status, body), toPeers: session.connectedPeers, with: .reliable)
    }

    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peer: MCPeerID,
                    withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        // One phone at a time
        guard let session, session.connectedPeers.isEmpty else { return invitationHandler(false, nil) }
        invitationHandler(true, session)
    }

    func session(_ session: MCSession, peer: MCPeerID, didChange change: MCSessionState) {
        DispatchQueue.main.async { [weak self] in
            guard let self, session === self.session else { return }
            if change == .connected { self.connected(peer.displayName) }
            else if change == .notConnected && session.connectedPeers.isEmpty { self.connected(nil) }
        }
    }

    /// A piece of the phone's sound: on to Listen and recording, at the time the phone heard it.
    func session(_ session: MCSession, didReceive data: Data, fromPeer peer: MCPeerID) {
        if data.first == RemoteMicLink.command {
            let name = String(decoding: data.dropFirst(), as: UTF8.self)
            DispatchQueue.main.async { [weak self] in self?.onCommand?(name) }
            return
        }
        guard data.first == RemoteMicLink.sound, useSound else { return }
        let arrived = RemoteMicLink.now()
        let n = (data.count - RemoteMicLink.header) / 2
        guard n > 0, let buffer = AVAudioPCMBuffer(pcmFormat: RemoteMicLink.local, frameCapacity: AVAudioFrameCount(n)),
              let out = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(n)
        let heardOnPhone = data.withUnsafeBytes { raw -> Double in
            for i in 0..<n {
                let s = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: RemoteMicLink.header + i * 2, as: Int16.self))
                out[i] = Float(s) / 32768
            }
            return Double(bitPattern: UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: 1, as: UInt64.self)))
        }
        // The quickest piece to arrive shows the clocks' difference best. Let it creep up slowly so
        // the two clocks drifting apart over a long session is followed too.
        let ended = heardOnPhone + Double(n) / RemoteMicLink.rate
        clock = min(arrived - ended, clock + 0.00002)
        let heard = heardOnPhone + clock - 0.004       // a few ms for even the quickest trip
        Microphone.shared.feed(buffer, AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: heard)))
    }
    func session(_ session: MCSession, didReceive stream: InputStream, withName name: String, fromPeer peer: MCPeerID) {}
    func session(_ session: MCSession, didStartReceivingResourceWithName name: String, fromPeer peer: MCPeerID, with progress: Progress) {}
    func session(_ session: MCSession, didFinishReceivingResourceWithName name: String, fromPeer peer: MCPeerID, at url: URL?, withError error: Error?) {}
}

// MARK: - The phone's screen: a remote, and the mic

struct RemoteMicView: View {
    @State private var sender = RemoteMicSender.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let s = sender.status
        VStack(spacing: 18) {
            HStack {
                Button("Done") { sender.stop(); dismiss() }
                Spacer()
                if connected && s.wantsSound {
                    Label("Mic", systemImage: "mic.fill").font(.subheadline.bold()).foregroundStyle(.green)
                        .opacity(0.5 + Double(sender.level) * 0.5)
                }
            }
            Spacer()
            Text(title).font(.title3.bold()).multilineTextAlignment(.center)
            Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Spacer()
            if connected {
                if s.recording != 0 {
                    Label(time(s.seconds), systemImage: "record.circle")
                        .font(.title3.monospacedDigit().bold())
                        .foregroundStyle(s.recording == 1 ? .red : .secondary)
                }
                // Play and pause: the big one, easy to find without looking
                Button { press("play") } label: {
                    Image(systemName: s.playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 64, weight: .semibold))
                        .frame(maxWidth: .infinity).frame(height: 180)
                }
                .buttonStyle(.borderedProminent).tint(s.playing ? .orange : .accentColor)
                .accessibilityLabel(s.playing ? "Pause" : "Play")
                HStack(spacing: 12) {
                    remoteButton("backward.end.fill", "Back to start") { press("restart") }
                    remoteButton(s.recording == 1 ? "pause.circle" : "record.circle",
                                 s.recording == 0 ? "Record" : s.recording == 1 ? "Pause recording" : "Resume recording",
                                 tint: .red) { press("record") }
                    if s.recording != 0 { remoteButton("stop.fill", "Stop recording") { press("stop") } }
                }
            }
        }
        .padding(24)
        .onAppear { sender.start() }
        .onDisappear { sender.stop() }
    }

    private func press(_ command: String) {
        sender.command(command)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    private func remoteButton(_ symbol: String, _ label: String, tint: Color = .primary, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 28, weight: .semibold))
                .frame(maxWidth: .infinity).frame(height: 72)
        }
        .buttonStyle(.bordered).tint(tint)
        .accessibilityLabel(label)
    }

    private func time(_ t: Int) -> String { "\(t / 60):" + String(format: "%02d", t % 60) }
    private var connected: Bool { if case .connected = sender.state { return true }; return false }
    private var title: String {
        switch sender.state {
        case .connected(let name): return "Connected to \(name)"
        case .noMic: return "Microphone access is off"
        default: return "Looking for your Mac…"
        }
    }
    private var detail: String {
        switch sender.state {
        case .connected: return sender.status.wantsSound
            ? "Your voice goes to the Mac for Listen and recordings. Keep this screen open."
            : "The Mac is using its own mic. Keep this screen open."
        case .noMic: return "Turn on Microphone for Teleprompter in Settings."
        default: return "Open Teleprompter on your Mac and turn on Connect iPhone in Settings. Both need Wi-Fi or Bluetooth on."
        }
    }
}
