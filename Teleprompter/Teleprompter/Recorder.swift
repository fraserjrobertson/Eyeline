import AVFoundation
import Photos
import UIKit

/// Records a take and saves it to Photos (or offers the share sheet if that fails).
///
/// The camera writes the picture (stabilised) and the sound is recorded here from the shared
/// microphone, so Listen keeps working while recording. Pause and Resume apply to both, and on
/// Stop the two are joined into one video.
final class Recorder {
    var onToast: ((String) -> Void)?
    /// Seconds to move the sound later (or earlier, if negative): fine-tuning on top of the built-in correction.
    var soundShift: Double = 0
    /// The phone's recording chain stamps frames a little earlier than the sound (tested by ear with
    /// both the built-in mic and a USB one, with stabilisation on), so sound always goes this much later.
    static let builtInShift = 0.025
    /// Something to show the share sheet from, if saving to Photos fails.
    var presenter: (() -> UIViewController?)?

    private var videoURL: URL?
    private var audioURL: URL?

    // Used on the audio thread as well, so guarded by a lock.
    private let audioLock = NSLock()
    private var audioFile: AVAudioFile?
    private var audioTarget: URL?    // where the sound goes; the file is made from the first buffer
    private var audioPaused = false
    private var converter: AVAudioConverter?
    private var framesWritten: AVAudioFramePosition = 0
    // Keeping the sound in time: each piece goes where the clock says it belongs, so a late start or a
    // gap while iOS restarts the mic can't shift everything after it.
    private var soundStart: Double?         // when the first sound written was heard (phone clock, seconds)
    private var pausedFor: Double = 0       // total time paused since then
    private var pausedAt: Double?
    private var padded: AVAudioFramePosition = 0, trimmed: AVAudioFramePosition = 0
    /// How long the mic takes to deliver sound (more for wireless mics); taken off each piece's time.
    private var micDelay: Double = 0

    /// Every recording's sound is stored in this one format. The microphone's own format can change
    /// part-way through (for example when the camera starts while Listen already has the mic running),
    /// so incoming sound is converted to this rather than dropped.
    private static let soundFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                                   channels: 1, interleaved: false)!

    func start() {
        finishAudio()
        let base = "Teleprompter \(Self.stamp())"
        let video = Self.workFolder.appendingPathComponent("\(base) picture.mov")
        videoURL = video
        CameraController.shared.startWriting(to: video)
        Diag.newTake()
        startAudio(base: base)
    }

    func pause() {
        audioLock.lock(); audioPaused = true; if soundStart != nil { pausedAt = Self.now() }; audioLock.unlock()
        CameraController.shared.setPaused(true)
    }

    func resume() {
        audioLock.lock()
        audioPaused = false
        if let p = pausedAt { pausedFor += Self.now() - p; pausedAt = nil }
        audioLock.unlock()
        CameraController.shared.setPaused(false)
    }

    func stop() {
        audioLock.lock(); let heard = soundStart; let paused = pausedFor; audioLock.unlock()
        let audio = finishAudio()
        Diag.log("record end: sound file \(audio == nil ? "none" : "ok")")
        guard let video = videoURL else { return }
        videoURL = nil
        if audio == nil { toast("This video has no sound: the microphone didn’t send any") }
        CameraController.shared.finishWriting { ok, pictureStart in
            guard ok else { return self.toast("Couldn’t save the video: the camera sent no picture") }
            // How much later the sound started than the picture (negative if it started first)
            var lead = 0.0
            if let heard, let pictureStart { lead = heard - pictureStart }
            lead += Self.builtInShift + self.soundShift
            Diag.log(String(format: "sound starts %.3f s after picture (adjustment %.0f ms), paused %.1f s", lead, self.soundShift * 1000, paused))
            self.combine(video: video, audio: audio, soundLate: lead) { self.save($0) }
        }
    }

    // MARK: Sound

    private func startAudio(base: String) {
        AVAudioApplication.requestRecordPermission { granted in
            DispatchQueue.main.async {
                guard granted else { return self.toast("Recording without sound (no microphone access)") }
                guard self.videoURL != nil else { return }   // already stopped
                let url = Self.workFolder.appendingPathComponent("\(base) sound.m4a")
                let s = AVAudioSession.sharedInstance()
                self.audioLock.lock(); self.audioTarget = url; self.audioPaused = false; self.micDelay = Microphone.shared.isRemote ? 0 : s.inputLatency; self.audioLock.unlock()
                self.audioURL = url
                do {
                    try Microphone.shared.add("record", timed: { buffer, when in self.write(buffer, at: when) })
                } catch {
                    self.finishAudio()
                    self.toast("Recording without sound (couldn’t use the microphone)")
                }
            }
        }
    }

    private static func now() -> Double { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }

    private func write(_ buffer: AVAudioPCMBuffer, at when: AVAudioTime) {
        audioLock.lock(); defer { audioLock.unlock() }
        guard !audioPaused, buffer.frameLength > 0 else { return }
        // When this sound was heard. Without a time from the mic, it ended just now.
        let heard = when.isHostTimeValid ? AVAudioTime.seconds(forHostTime: when.hostTime)
            : Self.now() - Double(buffer.frameLength) / buffer.format.sampleRate
        let heardAt = heard - micDelay
        let target = Self.soundFormat
        if audioFile == nil, let url = audioTarget {
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC,
                                           AVSampleRateKey: target.sampleRate,
                                           AVNumberOfChannelsKey: target.channelCount]
            audioFile = try? AVAudioFile(forWriting: url, settings: settings,
                                         commonFormat: target.commonFormat, interleaved: target.isInterleaved)
            audioTarget = nil
            let route = AVAudioSession.sharedInstance()
            micDelay = Microphone.shared.isRemote ? 0 : route.inputLatency   // the mic may have changed since Record was pressed; a phone allows for its own
            Diag.log(audioFile == nil ? "couldn’t create sound file"
                     : String(format: "first sound: %@, mic delay %.0f ms", "\(buffer.format)", micDelay * 1000))
        }
        guard let file = audioFile else { return }
        if soundStart == nil { soundStart = heardAt }
        // Where this sound belongs in the file, by the clock, against where the file has got to
        let rate = Self.soundFormat.sampleRate
        let due = AVAudioFramePosition(((heardAt - (soundStart ?? heardAt) - pausedFor) * rate).rounded())
        var skip: AVAudioFramePosition = 0
        let behind = due - framesWritten
        if behind > AVAudioFramePosition(rate * 0.02) {
            // Sound went missing (the mic restarting): fill the gap with silence so later sound stays in place
            let fill = min(behind, AVAudioFramePosition(rate * 10))
            if let quiet = AVAudioPCMBuffer(pcmFormat: Self.soundFormat, frameCapacity: AVAudioFrameCount(fill)) {
                quiet.frameLength = AVAudioFrameCount(fill)   // new buffers start silent
                if (try? file.write(from: quiet)) != nil { framesWritten += fill; padded += fill }
            }
        } else if behind < -AVAudioFramePosition(rate * 0.05) {
            skip = -behind   // ahead of the clock: drop the overlap
        }

        let input = buffer.format
        if input.sampleRate == target.sampleRate, input.channelCount == target.channelCount,
           input.commonFormat == target.commonFormat, input.isInterleaved == target.isInterleaved {
            writeTrimmed(buffer, skip: skip, to: file)
            return
        }
        if converter?.inputFormat != input {
            converter = AVAudioConverter(from: input, to: target)
            converter?.downmix = true
        }
        guard let converter else { return }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / input.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var supplied = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, out.frameLength > 0 { writeTrimmed(out, skip: skip, to: file) }
    }

    /// Writes the buffer, leaving out its first `skip` frames.
    private func writeTrimmed(_ buffer: AVAudioPCMBuffer, skip: AVAudioFramePosition, to file: AVAudioFile) {
        let n = AVAudioFramePosition(buffer.frameLength)
        if skip <= 0 {
            if (try? file.write(from: buffer)) != nil { framesWritten += n }
            return
        }
        trimmed += min(skip, n)
        guard skip < n, let rest = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: AVAudioFrameCount(n - skip)),
              let from = buffer.floatChannelData, let to = rest.floatChannelData else { return }
        rest.frameLength = AVAudioFrameCount(n - skip)
        for c in 0..<Int(buffer.format.channelCount) {
            to[c].update(from: from[c] + Int(skip), count: Int(n - skip))
        }
        if (try? file.write(from: rest)) != nil { framesWritten += n - skip }
    }

    @discardableResult
    private func finishAudio() -> URL? {
        Microphone.shared.remove("record")
        audioLock.lock()
        let wrote = audioFile != nil && framesWritten > 0
        if audioURL != nil { Diag.log("sound frames written: \(framesWritten), silence added \(padded), trimmed \(trimmed)") }
        audioFile = nil; audioTarget = nil; converter = nil; framesWritten = 0   // releasing the file finishes it
        soundStart = nil; pausedFor = 0; pausedAt = nil; padded = 0; trimmed = 0
        audioLock.unlock()
        defer { audioURL = nil }
        return wrote ? audioURL : nil
    }

    // MARK: Joining picture and sound

    /// Puts the picture on a clean timeline from zero and adds the sound, `soundLate` seconds after
    /// the first frame (as the phone's clock measured it), so the two stay in step.
    private func combine(video: URL, audio: URL?, soundLate: Double, done: @escaping (URL) -> Void) {
        Task {
            let output = video.deletingLastPathComponent()
                .appendingPathComponent(video.lastPathComponent.replacingOccurrences(of: " picture.", with: "."))
                .deletingPathExtension().appendingPathExtension("mov")
            do {
                let picture = AVURLAsset(url: video)
                guard let videoTrack = try await picture.loadTracks(withMediaType: .video).first else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                // Paused time is already left out as the camera writes, so the picture is one stretch. (Cutting
                // out any other gap in the picture would pull the sound after it out of time.)
                let stretches = [try await videoTrack.load(.timeRange)]

                let mix = AVMutableComposition()
                let v = mix.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
                var length = CMTime.zero
                for stretch in stretches {
                    try v?.insertTimeRange(stretch, of: videoTrack, at: length)
                    length = length + stretch.duration
                }
                v?.preferredTransform = try await videoTrack.load(.preferredTransform)

                // The sound file must stay open until the export is done: a track from a file that
                // has been let go of can't be added, which used to drop the sound from every video.
                let soundFile = audio.map { AVURLAsset(url: $0) }
                let audioTrack: AVAssetTrack? = if let soundFile { try await soundFile.loadTracks(withMediaType: .audio).first } else { nil }
                if audio != nil { Diag.log("picture \(length.seconds) s, sound track \(audioTrack == nil ? "missing" : "found")") }
                if let audioTrack {
                    let sound = try await audioTrack.load(.timeRange)
                    Diag.log("sound \(sound.duration.seconds) s from \(sound.start.seconds)")
                    let a = mix.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                    // Put the sound where it was heard: later than the first frame, it starts that much in;
                    // earlier, the part from before the picture began is left out.
                    let late = CMTime(seconds: max(0, soundLate), preferredTimescale: 48_000)
                    let early = CMTime(seconds: max(0, -soundLate), preferredTimescale: 48_000)
                    let from = sound.start + early
                    let room = CMTimeMinimum(length - late, sound.duration - early)
                    if room > .zero {
                        try a?.insertTimeRange(CMTimeRange(start: from, duration: room), of: audioTrack, at: late)
                    }
                }

                var exported = await Self.export(mix, to: output, preset: AVAssetExportPresetPassthrough)
                if !exported { exported = await Self.export(mix, to: output, preset: AVAssetExportPresetHEVCHighestQuality) }
                if !exported { exported = await Self.export(mix, to: output, preset: AVAssetExportPresetHighestQuality) }
                withExtendedLifetime(soundFile) {}
                let tracks = (try? await AVURLAsset(url: output).load(.tracks).map { $0.mediaType.rawValue }) ?? []
                Diag.log("export \(exported ? "ok" : "failed"), tracks: \(tracks)")
                guard exported else { throw CocoaError(.fileWriteUnknown) }
                try? FileManager.default.removeItem(at: video)
                if let audio { try? FileManager.default.removeItem(at: audio) }
                await MainActor.run { done(output) }
            } catch {
                Diag.log("combine failed: \(error)")
                // Keep the recording as it came, rather than lose it.
                await MainActor.run {
                    self.toast(audio == nil ? "Couldn’t tidy the video, saving it as recorded" : "Couldn’t add the sound, saving the picture only")
                    done(video)
                }
            }
        }
    }

    private static func export(_ asset: AVAsset, to url: URL, preset: String) async -> Bool {
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { Diag.log("no export session for \(preset)"); return false }
        try? FileManager.default.removeItem(at: url)
        session.outputURL = url
        session.outputFileType = .mov
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { cont.resume() }
        }
        if session.status != .completed { Diag.log("export \(preset) failed: \(session.error.map { "\($0)" } ?? "no error")") }
        return session.status == .completed
    }

    // MARK: Saving

    private func save(_ url: URL) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async { self.share(url, note: "Photos access is off, so choose where to save the video") }
                return
            }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }) { ok, _ in
                DispatchQueue.main.async {
                    if ok {
                        self.toast("Video saved to Photos")
                        Haptics.play("success")
                        try? FileManager.default.removeItem(at: url)
                    } else {
                        self.share(url, note: "Couldn’t add it to Photos, so choose where to save the video")
                    }
                }
            }
        }
    }

    private func share(_ url: URL, note: String) {
        toast(note)
        Haptics.play("warning")
        guard let top = presenter?() else { return }
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = top.view
        sheet.popoverPresentationController?.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
        top.present(sheet, animated: true)
    }

    private func toast(_ text: String) {
        DispatchQueue.main.async { self.onToast?(text) }
    }

    // MARK: Helpers

    private static var workFolder: URL { FileManager.default.temporaryDirectory }

    private static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f.string(from: Date())
    }
}
