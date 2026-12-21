import AVFoundation
import UIKit

/// Runs the camera natively, so recordings get Apple's video stabilisation (a web page can't turn it on).
///
/// The picture is shown in `previewView`, which sits behind the see-through web view, and while
/// recording each frame is written straight to a video file. Paused stretches are left out of the
/// file's timeline, so the picture runs on without gaps, just like the sound.
final class CameraController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    static let shared = CameraController()

    let previewView = PreviewView()
    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "camera.session")
    private let frameQueue = DispatchQueue(label: "camera.frames")
    private var input: AVCaptureDeviceInput?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationWatch: [NSKeyValueObservation] = []

    // Recording state, only touched on frameQueue.
    private var writer: AVAssetWriter?
    private var writerInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var target: URL?
    private var paused = false
    private var offset = CMTime.zero         // total paused time, taken off every later frame
    private var lastTime = CMTime.invalid    // last frame written (on the source clock)
    private var resumeGap = false            // the next frame is the first after a pause
    private var frames = 0
    private var firstTime = CMTime.invalid   // first frame written (on the source clock)
    // Stabilisation hands frames over about half a second after they're taken, so on Stop the writer
    // waits for every frame taken before the Stop, then finishes.
    private var stopAt = CMTime.invalid      // the Stop, on the source clock
    private var finish: (() -> Void)?

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    override init() {
        super.init()
        previewView.backgroundColor = .black
        previewView.previewLayer.videoGravity = .resizeAspectFill
        previewView.previewLayer.session = session
        previewView.isHidden = true
        // The app's own microphone code owns the sound setup; the camera must leave it alone.
        session.automaticallyConfiguresApplicationAudioSession = false
    }

    struct Info { let id: String; let front: Bool; let cameras: [(id: String, name: String)]; let stabilisation: String }

    /// Turns the camera on ("user" = front, "environment" = back, or a camera's id).
    func open(id: String) async throws -> Info {
        try await withCheckedThrowingContinuation { cont in
            open(id: id) { result in
                switch result {
                case .success(let d):
                    let list = (d["cameras"] as? [[String: String]] ?? []).map { (id: $0["id"] ?? "", name: $0["label"] ?? "") }
                    cont.resume(returning: Info(id: d["id"] as? String ?? "", front: (d["facing"] as? String) == "user",
                                                cameras: list, stabilisation: d["stabilisation"] as? String ?? ""))
                case .failure(let e): cont.resume(throwing: e)
                }
            }
        }
    }

    /// Shows or hides the picture behind the script (it keeps running, and recording, either way).
    func setShown(_ on: Bool) { previewView.isHidden = !on || input == nil }

    // MARK: Camera

    struct Unavailable: LocalizedError { var errorDescription: String? { "No camera available" } }
    struct Denied: LocalizedError { var errorDescription: String? { "Camera access is turned off in Settings" } }

    private static func cameras() -> [AVCaptureDevice] {
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera]
        #if targetEnvironment(macCatalyst)
        types += [.external, .continuityCamera]   // webcams and an iPhone used as the Mac's camera
        #endif
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified).devices
    }

    /// "user" = front, "environment" = back, anything else a particular camera's id.
    private static func device(for id: String) -> AVCaptureDevice? {
        let all = cameras()
        switch id {
        case "user": return all.first { $0.position == .front } ?? all.first   // a Mac's camera may not say which way it faces
        case "environment": return all.first { $0.position == .back && $0.deviceType == .builtInWideAngleCamera }
                                 ?? all.first { $0.position == .back }
        default: return all.first { $0.uniqueID == id } ?? all.first { $0.position == .front } ?? all.first
        }
    }

    private func open(id: String, done: @escaping (Result<[String: Any], Error>) -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { granted in
            guard granted else { return DispatchQueue.main.async { done(.failure(Denied())) } }
            self.sessionQueue.async {
                guard let device = Self.device(for: id), let newInput = try? AVCaptureDeviceInput(device: device) else {
                    return DispatchQueue.main.async { done(.failure(Unavailable())) }
                }
                self.session.beginConfiguration()
                if let old = self.input { self.session.removeInput(old) }
                if self.session.canSetSessionPreset(.hd1920x1080) { self.session.sessionPreset = .hd1920x1080 }
                else { self.session.sessionPreset = .high }
                guard self.session.canAddInput(newInput) else {
                    self.session.commitConfiguration()
                    return DispatchQueue.main.async { done(.failure(Unavailable())) }
                }
                self.session.addInput(newInput)
                self.input = newInput
                if !self.session.outputs.contains(self.output), self.session.canAddOutput(self.output) {
                    self.output.alwaysDiscardsLateVideoFrames = false   // keep every frame for the recording
                    self.output.setSampleBufferDelegate(self, queue: self.frameQueue)
                    self.session.addOutput(self.output)
                }
                let mode = self.stabilise(device)
                self.session.commitConfiguration()
                if !self.session.isRunning { self.session.startRunning() }
                Diag.log("camera open: \(device.localizedName), \(self.session.sessionPreset.rawValue), stabilisation \(mode)")

                let list = Self.cameras().map { ["id": $0.uniqueID, "label": $0.localizedName] }
                DispatchQueue.main.async {
                    self.watchRotation(device)
                    self.previewView.isHidden = false
                    done(.success(["id": device.uniqueID, "facing": device.position == .front ? "user" : "environment",
                                   "cameras": list, "stabilisation": mode]))
                }
            }
        }
    }

    /// Turns on the strongest stabilisation this camera offers, like the Camera app's video mode.
    private func stabilise(_ device: AVCaptureDevice) -> String {
        guard let connection = output.connection(with: .video), connection.isVideoStabilizationSupported else { return "unsupported" }
        let format = device.activeFormat
        let modes: [(AVCaptureVideoStabilizationMode, String)] = [(.cinematic, "cinematic"), (.standard, "standard"), (.auto, "auto")]
        for (mode, name) in modes where format.isVideoStabilizationModeSupported(mode) {
            connection.preferredVideoStabilizationMode = mode
            return name
        }
        return "unsupported"
    }

    /// Keeps the preview and the recording level with the horizon as the phone turns.
    private func watchRotation(_ device: AVCaptureDevice) {
        rotationWatch = []
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewView.previewLayer)
        rotation = coordinator
        let applyPreview = { [weak self] in
            guard let c = self?.previewView.previewLayer.connection else { return }
            let angle = coordinator.videoRotationAngleForHorizonLevelPreview
            if c.isVideoRotationAngleSupported(angle) { c.videoRotationAngle = angle }
        }
        let applyCapture = { [weak self] in
            guard let self else { return }
            let angle = coordinator.videoRotationAngleForHorizonLevelCapture
            // Don't turn the picture part-way through a recording: the file's shape is already set.
            self.frameQueue.async {
                guard self.writer == nil, let c = self.output.connection(with: .video), c.isVideoRotationAngleSupported(angle) else { return }
                c.videoRotationAngle = angle
            }
        }
        applyPreview(); applyCapture()
        rotationWatch = [
            coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { _, _ in DispatchQueue.main.async(execute: applyPreview) },
            coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { _, _ in DispatchQueue.main.async(execute: applyCapture) },
        ]
    }

    func close() {
        previewView.isHidden = true
        rotationWatch = []; rotation = nil
        sessionQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
            self.session.beginConfiguration()
            if let old = self.input { self.session.removeInput(old) }
            self.input = nil
            self.session.commitConfiguration()
        }
    }

    var isOpen: Bool { input != nil }

    // MARK: Recording

    func startWriting(to url: URL) {
        frameQueue.async {
            self.finish?()   // a take still waiting for its last frames finishes first
            self.writer = nil; self.writerInput = nil; self.adaptor = nil
            self.target = url; self.paused = false; self.offset = .zero
            self.lastTime = .invalid; self.resumeGap = false; self.frames = 0; self.firstTime = .invalid
            self.stopAt = .invalid; self.finish = nil
            try? FileManager.default.removeItem(at: url)
        }
    }

    func setPaused(_ value: Bool) {
        frameQueue.async {
            if self.paused && !value { self.resumeGap = true }
            self.paused = value
        }
    }

    /// Finishes the file. Calls back on the main queue with whether a video was written, and when
    /// (in seconds on the phone's clock, the one the microphone's times use) its first frame was taken.
    func finishWriting(_ done: @escaping (Bool, Double?) -> Void) {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        frameQueue.async {
            self.target = nil
            guard self.writer?.status == .writing else { return self.endWriting(done) }
            // Keep taking frames until one from after the Stop arrives (or a second has passed)
            self.stopAt = self.session.synchronizationClock.map { CMSyncConvertTime(now, from: CMClockGetHostTimeClock(), to: $0) } ?? now
            var called = false
            self.finish = { if !called { called = true; self.endWriting(done) } }
            self.frameQueue.asyncAfter(deadline: .now() + 1.0) { self.finish?() }
        }
    }

    private func endWriting(_ done: @escaping (Bool, Double?) -> Void) {
        do {
            self.finish = nil; self.stopAt = .invalid
            guard let writer = self.writer, writer.status == .writing else {
                Diag.log("picture: no frames written")
                self.writer = nil
                return DispatchQueue.main.async { done(false, nil) }
            }
            let count = self.frames
            var start: Double?
            if self.firstTime.isValid {
                let host = self.session.synchronizationClock.map { CMSyncConvertTime(self.firstTime, from: $0, to: CMClockGetHostTimeClock()) } ?? self.firstTime
                start = host.seconds
            }
            self.writerInput?.markAsFinished()
            writer.finishWriting {
                Diag.log("picture: \(count) frames, \(writer.status == .completed ? "ok" : "failed \(String(describing: writer.error))")")
                DispatchQueue.main.async { done(writer.status == .completed, start) }
            }
            self.writer = nil; self.writerInput = nil; self.adaptor = nil
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if stopAt.isValid, time > stopAt { finish?(); return }
        guard !paused else { return }

        if writer == nil, let url = target {
            guard let w = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { target = nil; return }
            let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
            // Plain H.264 at a high bit rate: plays everywhere and keeps the picture sharp.
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: max(6_000_000, width * height * 6),
                    AVVideoExpectedSourceFrameRateKey: 30,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                ] as [String: Any],
            ]
            // A setting the writer refuses would crash the app, so check first.
            guard w.canApply(outputSettings: settings, forMediaType: .video) else {
                Diag.log("picture settings refused for \(width)x\(height)"); target = nil; return
            }
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            guard w.canAdd(input) else { target = nil; return }
            w.add(input)
            adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
            guard w.startWriting() else { Diag.log("picture writer failed: \(String(describing: w.error))"); target = nil; return }
            w.startSession(atSourceTime: time)
            writer = w; writerInput = input
            let mode = connection.activeVideoStabilizationMode.rawValue
            Diag.log("picture start: \(width)x\(height), stabilisation active mode \(mode)")
        }
        guard let writerInput, let adaptor, writer?.status == .writing else { return }

        if resumeGap, lastTime.isValid {
            // Take the paused time out, leaving one frame's length between the last frame and this one.
            offset = offset + (time - lastTime) - CMTime(value: 1, timescale: 30)
            resumeGap = false
        }
        let stamped = time - offset
        guard writerInput.isReadyForMoreMediaData else { return }
        if adaptor.append(pixels, withPresentationTime: stamped) {
            frames += 1; lastTime = time
            if !firstTime.isValid { firstTime = time }
        }
    }
}
