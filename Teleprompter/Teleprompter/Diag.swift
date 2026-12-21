import AVFoundation
import os

/// A short running note of what the microphone and recorder did, kept in the app's Documents
/// folder (diag.log) so a recording problem on the phone can be traced afterwards.
enum Diag {
    private static let queue = DispatchQueue(label: "diag")
    private static var url: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("diag.log")
    }
    private static var watching = false

    private static let system = Logger(subsystem: "com.fraserrobertson.Teleprompter", category: "diag")

    static func log(_ text: String) {
        system.notice("\(text, privacy: .public)")   // also in the system log, where a Mac's protected app folder can't be read
        let line = "\(Date().formatted(.dateTime.hour().minute().second())) \(text)\n"
        queue.async {
            guard let data = line.data(using: .utf8) else { return }
            if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(data); try? h.close() }
            else { try? data.write(to: url) }
        }
    }

    /// Starts a fresh log for a new recording and notes every sound route change while it runs.
    static func newTake() {
        queue.async { try? FileManager.default.removeItem(at: url) }
        let s = AVAudioSession.sharedInstance()
        log("record start: category \(s.category.rawValue), mode \(s.mode.rawValue), input \(s.currentRoute.inputs.first?.portName ?? "none")")
        guard !watching else { return }
        watching = true
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 99
            let s = AVAudioSession.sharedInstance()
            log("route change \(reason): category \(s.category.rawValue), input \(s.currentRoute.inputs.first?.portName ?? "none")")
        }
    }
}
