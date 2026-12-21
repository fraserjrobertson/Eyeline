import AVFoundation
import Photos
import UIKit
import WebKit

/// Builds a recording and saves it to Photos (or offers the share sheet if that fails).
///
/// The page records the camera picture and sends it here one second at a time. The sound is
/// recorded here from the shared microphone, so voice-paced scrolling keeps working while
/// recording. Pause and Resume apply to both, and on Stop the two are joined into one video.
final class RecordingSaver: NSObject, WKScriptMessageHandler {
    weak var webView: WKWebView?

    private var handle: FileHandle?
    private var videoURL: URL?
    private var audioURL: URL?

    // Used on the audio thread as well, so guarded by a lock.
    private let audioLock = NSLock()
    private var audioFile: AVAudioFile?
    private var audioTarget: URL?    // where the sound goes; the file is made from the first buffer
    private var audioPaused = false
    private var converter: AVAudioConverter?
    private var framesWritten: AVAudioFramePosition = 0
    private var soundExpected = false
    private var nativeCamera = false   // the picture comes from the app's own camera, not the page

    /// Every recording's sound is stored in this one format. The microphone's own format can change
    /// part-way through (for example when the camera or recorder starts while Listen already has the
    /// mic running), so incoming sound is converted to this rather than dropped.
    private static let soundFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                                   channels: 1, interleaved: false)!

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let op = body["op"] as? String else { return }
        switch op {
        case "start":
            finishAudio()
            try? handle?.close()
            nativeCamera = body["native"] as? Bool == true
            let ext = (body["ext"] as? String) == "webm" && !nativeCamera ? "webm" : "mp4"
            let base = "Teleprompter \(Self.stamp())"
            let video = Self.workFolder.appendingPathComponent("\(base) picture.\(ext)")
            videoURL = video
            if nativeCamera {
                handle = nil
                CameraController.shared.startWriting(to: video)
            } else {
                FileManager.default.createFile(atPath: video.path, contents: nil)
                handle = try? FileHandle(forWritingTo: video)
            }
            soundExpected = body["audio"] as? Bool == true
            Diag.newTake()
            if soundExpected { startAudio(base: base) }
        case "chunk":
            if let text = body["data"] as? String, let data = Data(base64Encoded: text) {
                try? handle?.write(contentsOf: data)
            }
        case "pause":
            audioLock.lock(); audioPaused = true; audioLock.unlock()
            if nativeCamera { CameraController.shared.setPaused(true) }
        case "resume":
            audioLock.lock(); audioPaused = false; audioLock.unlock()
            if nativeCamera { CameraController.shared.setPaused(false) }
        case "end":
            try? handle?.close()
            handle = nil
            let audio = finishAudio()
            Diag.log("record end: sound file \(audio == nil ? "none" : "ok")")
            guard let video = videoURL else { return }
            videoURL = nil
            if soundExpected && audio == nil { toast("This video has no sound: the microphone didn’t send any") }
            soundExpected = false
            if nativeCamera {
                nativeCamera = false
                CameraController.shared.finishWriting { ok in
                    guard ok else { return self.toast("Couldn’t save the video: the camera sent no picture") }
                    self.combine(video: video, audio: audio) { self.save($0) }
                }
            } else {
                combine(video: video, audio: audio) { self.save($0) }
            }
        default:
            break
        }
    }

    // MARK: Sound

    private func startAudio(base: String) {
        AVAudioApplication.requestRecordPermission { granted in
            DispatchQueue.main.async {
                guard granted else {
                    self.soundExpected = false
                    return self.toast("Recording without sound (no microphone access)")
                }
                guard self.videoURL != nil else { return }   // already stopped
                let url = Self.workFolder.appendingPathComponent("\(base) sound.m4a")
                self.audioLock.lock(); self.audioTarget = url; self.audioPaused = false; self.audioLock.unlock()
                self.audioURL = url
                do {
                    try Microphone.shared.add("record") { buffer in self.write(buffer) }
                } catch {
                    self.finishAudio()
                    self.toast("Recording without sound (couldn’t use the microphone)")
                }
            }
        }
    }

    private func write(_ buffer: AVAudioPCMBuffer) {
        audioLock.lock(); defer { audioLock.unlock() }
        guard !audioPaused, buffer.frameLength > 0 else { return }
        let target = Self.soundFormat
        if audioFile == nil, let url = audioTarget {
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC,
                                           AVSampleRateKey: target.sampleRate,
                                           AVNumberOfChannelsKey: target.channelCount]
            audioFile = try? AVAudioFile(forWriting: url, settings: settings,
                                         commonFormat: target.commonFormat, interleaved: target.isInterleaved)
            audioTarget = nil
            Diag.log(audioFile == nil ? "couldn’t create sound file" : "first sound: \(buffer.format)")
        }
        guard let file = audioFile else { return }

        let input = buffer.format
        if input.sampleRate == target.sampleRate, input.channelCount == target.channelCount,
           input.commonFormat == target.commonFormat, input.isInterleaved == target.isInterleaved {
            if (try? file.write(from: buffer)) != nil { framesWritten += AVAudioFramePosition(buffer.frameLength) }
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
        if error == nil, out.frameLength > 0, (try? file.write(from: out)) != nil {
            framesWritten += AVAudioFramePosition(out.frameLength)
        }
    }

    @discardableResult
    private func finishAudio() -> URL? {
        Microphone.shared.remove("record")
        audioLock.lock()
        let wrote = audioFile != nil && framesWritten > 0
        if audioURL != nil { Diag.log("sound frames written: \(framesWritten)") }
        audioFile = nil; audioTarget = nil; converter = nil; framesWritten = 0   // releasing the file finishes it
        audioLock.unlock()
        defer { audioURL = nil }
        return wrote ? audioURL : nil
    }

    // MARK: Joining picture and sound

    /// Rebuilds the video on a clean timeline and adds the sound.
    ///
    /// The web view's recorder stamps frames with the phone's clock (time since it was last
    /// restarted), so its files can claim to be hours long and may keep gaps where recording was
    /// paused. Reading the real frame times and laying the stretches end to end from zero fixes both.
    private func combine(video: URL, audio: URL?, done: @escaping (URL) -> Void) {
        Task {
            let output = video.deletingLastPathComponent()
                .appendingPathComponent(video.lastPathComponent.replacingOccurrences(of: " picture.", with: "."))
                .deletingPathExtension().appendingPathExtension("mp4")
            do {
                let picture = AVURLAsset(url: video)
                guard let videoTrack = try await picture.loadTracks(withMediaType: .video).first else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                let map = try await videoTrack.load(.segments)
                var stretches = Self.recordedStretches(of: videoTrack, in: picture, map: map)
                if stretches.isEmpty { stretches = [try await videoTrack.load(.timeRange)] }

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
                    try a?.insertTimeRange(CMTimeRange(start: sound.start, duration: CMTimeMinimum(length, sound.duration)),
                                           of: audioTrack, at: .zero)
                }

                var exported = await Self.export(mix, to: output, preset: AVAssetExportPresetPassthrough)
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

    /// The stretches of time that actually hold frames, split wherever frames stop for over half a second.
    /// Times are worked out where the frames are stored, then moved onto the track's own timeline
    /// with the file's map (`map`), which is what the composition works in.
    private static func recordedStretches(of track: AVAssetTrack, in asset: AVAsset,
                                          map: [AVAssetTrackSegment]) -> [CMTimeRange] {
        guard let reader = try? AVAssetReader(asset: asset) else { return [] }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)   // no decoding: just timings
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return [] }
        reader.add(output)
        guard reader.startReading() else { return [] }
        defer { reader.cancelReading() }

        var stretches: [CMTimeRange] = []
        var first = CMTime.invalid, last = CMTime.invalid
        var frame = CMTime(value: 1, timescale: 30)
        let gap = CMTime(value: 1, timescale: 2)
        while let sample = output.copyNextSampleBuffer() {
            let time = CMSampleBufferGetPresentationTimeStamp(sample)
            guard time.isValid, CMSampleBufferGetNumSamples(sample) > 0 else { continue }
            let length = CMSampleBufferGetDuration(sample)
            if length.isValid, length > .zero, length < gap { frame = length }
            if !first.isValid {
                first = time
            } else if time > last + gap {
                stretches.append(CMTimeRange(start: first, end: last + frame))
                first = time
            }
            if !last.isValid || time > last { last = time }
        }
        if first.isValid { stretches.append(CMTimeRange(start: first, end: last + frame)) }
        return stretches.map { CMTimeRange(start: onTrack($0.start, map), duration: $0.duration) }
    }

    private static func onTrack(_ time: CMTime, _ map: [AVAssetTrackSegment]) -> CMTime {
        let parts = map.filter { !$0.isEmpty }
        let tiny = CMTime(value: 1, timescale: 1000)
        guard let part = parts.first(where: {
            time >= $0.timeMapping.source.start - tiny && time <= $0.timeMapping.source.end + tiny
        }) ?? parts.first else { return time }
        return part.timeMapping.target.start + (time - part.timeMapping.source.start)
    }

    private static func export(_ asset: AVAsset, to url: URL, preset: String) async -> Bool {
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { Diag.log("no export session for \(preset)"); return false }
        try? FileManager.default.removeItem(at: url)
        session.outputURL = url
        session.outputFileType = .mp4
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
        guard let webView else { return }
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = webView
        sheet.popoverPresentationController?.sourceRect = CGRect(x: webView.bounds.midX, y: webView.bounds.midY, width: 1, height: 1)
        var top = webView.window?.rootViewController
        while let next = top?.presentedViewController { top = next }
        top?.present(sheet, animated: true)
    }

    private func toast(_ text: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: [text]),
              let json = String(data: data, encoding: .utf8) else { return }
        webView?.evaluateJavaScript("window.__toast && window.__toast(\(json)[0])")
    }

    // MARK: Helpers

    private static var workFolder: URL { FileManager.default.temporaryDirectory }

    private static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f.string(from: Date())
    }
}
