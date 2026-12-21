import AVFoundation
import MultipeerConnectivity
import Observation
import SwiftUI

/// Your iPhone as the microphone for the app on a Mac (or iPad). The phone sends its sound over
/// Wi-Fi or Bluetooth; the Mac uses it for Listen and for recordings, in place of its own mic.
///
/// Each piece of sound carries the time the phone heard it. The Mac works out the difference between
/// the two clocks from the quickest pieces to arrive, so recordings stay in step with the camera
/// even when the network is slow for a moment.
enum RemoteMicLink {
    static let service = "tp-mic"
    static let rate = 48_000.0
    static let wire = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: true)!
    static let local = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
    static let header = 12   // heard-at time (Float64) and a running number (UInt32)
    static func now() -> Double { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }
}

// MARK: - The phone: sends its mic

@Observable
final class RemoteMicSender: NSObject, MCSessionDelegate, MCNearbyServiceBrowserDelegate {
    enum State: Equatable { case off, looking, connected(String), noMic }
    private(set) var state = State.off
    private(set) var level: Float = 0                 // 0–1, for the meter

    @ObservationIgnored private let me = MCPeerID(displayName: UIDevice.current.name)
    @ObservationIgnored private var session: MCSession?
    @ObservationIgnored private var browser: MCNearbyServiceBrowser?
    @ObservationIgnored private var converter: AVAudioConverter?
    @ObservationIgnored private var seq: UInt32 = 0
    @ObservationIgnored private var delay = 0.0
    @ObservationIgnored private var lastLevel = 0.0

    func start() {
        guard state == .off else { return }
        let s = MCSession(peer: me, securityIdentity: nil, encryptionPreference: .required)
        s.delegate = self
        session = s
        let b = MCNearbyServiceBrowser(peer: me, serviceType: RemoteMicLink.service)
        b.delegate = self
        b.startBrowsingForPeers()
        browser = b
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

    func stop() {
        guard state != .off else { return }
        Microphone.shared.remove("remote")
        browser?.stopBrowsingForPeers(); browser = nil
        session?.disconnect(); session = nil
        state = .off; level = 0
    }

    /// Called on the mic's own thread for each piece of sound.
    private func send(_ buffer: AVAudioPCMBuffer, _ when: AVAudioTime) {
        guard let session, !session.connectedPeers.isEmpty, buffer.frameLength > 0 else { return }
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
            DispatchQueue.main.async { self.level = l }
        }
    }

    // Find the Mac and connect to it
    func browser(_ browser: MCNearbyServiceBrowser, foundPeer peer: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        guard let session, session.connectedPeers.isEmpty else { return }
        browser.invitePeer(peer, to: session, withContext: nil, timeout: 15)
    }
    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peer: MCPeerID) {}

    func session(_ session: MCSession, peer: MCPeerID, didChange change: MCSessionState) {
        DispatchQueue.main.async {
            guard session === self.session else { return }
            switch change {
            case .connected:
                self.state = .connected(peer.displayName)
            case .notConnected where session.connectedPeers.isEmpty:
                if case .connected = self.state { self.state = .looking }
                // Look again, so the Mac is found when it comes back
                self.browser?.stopBrowsingForPeers(); self.browser?.startBrowsingForPeers()
            default: break
            }
        }
    }
    func session(_ session: MCSession, didReceive data: Data, fromPeer peer: MCPeerID) {}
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
    @ObservationIgnored private let me = MCPeerID(displayName: UIDevice.current.name)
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
        Microphone.shared.setRemote(name != nil)
        Diag.log(name.map { "phone mic connected: \($0)" } ?? "phone mic disconnected")
        onChange?(name)
    }

    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peer: MCPeerID,
                    withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        // One phone at a time
        guard let session, session.connectedPeers.isEmpty else { return invitationHandler(false, nil) }
        invitationHandler(true, session)
    }

    func session(_ session: MCSession, peer: MCPeerID, didChange change: MCSessionState) {
        DispatchQueue.main.async {
            guard session === self.session else { return }
            if change == .connected { self.connected(peer.displayName) }
            else if change == .notConnected && session.connectedPeers.isEmpty { self.connected(nil) }
        }
    }

    /// A piece of the phone's sound: on to Listen and recording, at the time the phone heard it.
    func session(_ session: MCSession, didReceive data: Data, fromPeer peer: MCPeerID) {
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
            return Double(bitPattern: UInt64(littleEndian: raw.loadUnaligned(as: UInt64.self)))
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

// MARK: - The phone's screen while it's a mic

struct RemoteMicView: View {
    @State private var sender = RemoteMicSender()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            ZStack {
                Circle().fill(tint.opacity(0.15)).frame(width: 160, height: 160)
                    .scaleEffect(1 + CGFloat(sender.level) * 0.35)
                    .animation(.easeOut(duration: 0.12), value: sender.level)
                Image(systemName: connected ? "mic.fill" : "mic").font(.system(size: 60, weight: .medium)).foregroundStyle(tint)
            }
            Text(title).font(.title2.bold()).multilineTextAlignment(.center)
            Text(detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Spacer()
            Button { sender.stop(); dismiss() } label: { Text("Stop").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).controlSize(.large)
        }
        .padding(32)
        .onAppear { sender.start() }
        .onDisappear { sender.stop() }
    }

    private var connected: Bool { if case .connected = sender.state { return true }; return false }
    private var tint: Color { connected ? .green : .secondary }
    private var title: String {
        switch sender.state {
        case .connected(let name): return "Microphone for \(name)"
        case .noMic: return "Microphone access is off"
        default: return "Looking for your Mac…"
        }
    }
    private var detail: String {
        switch sender.state {
        case .connected: return "Your voice goes to the teleprompter on your Mac, for Listen and recordings. Keep this screen open."
        case .noMic: return "Turn on Microphone for Teleprompter in Settings."
        default: return "Open Teleprompter on your Mac and turn on Use iPhone as mic in Settings. Both need Wi-Fi or Bluetooth on."
        }
    }
}
