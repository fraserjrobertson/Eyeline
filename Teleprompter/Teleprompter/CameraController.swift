import AVFoundation
import UIKit
import WebKit

/// Runs the camera natively, so recordings get Apple's video stabilisation (a web page can't turn it on).
///
/// The picture is shown in `previewView`, which sits behind the see-through web view, and while
/// recording each frame is written straight to a video file. Paused stretches are left out of the
/// file's timeline, so the picture runs on without gaps, just like the sound.
final class CameraController: NSObject, WKScriptMessageHandlerWithReply, AVCaptureVideoDataOutputSampleBufferDelegate {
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

    // MARK: Messages from the page

    /// "camera" messages: {op: "open", id}, {op: "close"}, {op: "show", on}.
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let body = message.body as? [String: Any], let op = body["op"] as? String else {
            return replyHandler(nil, "bad message")
        }
        switch op {
        case "open":
            open(id: body["id"] as? String ?? "user") { result in
                switch result {
                case .success(let info): replyHandler(info, nil)
                case .failure(let error): replyHandler(nil, error.localizedDescription)
                }
            }
        case "close":
            close(); replyHandler(true, nil)
        case "show":
            previewView.isHidden = !(body["on"] as? Bool ?? true) || input == nil
            replyHandler(true, nil)
        default:
            replyHandler(nil, "unknown op")
        }
    }

    // MARK: Camera

    struct Unavailable: LocalizedError { var errorDescription: String? { "NotFoundError" } }
    struct Denied: LocalizedError { var errorDescription: String? { "NotAllowedError" } }

    private static func cameras() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera],
            mediaType: .video, position: .unspecified).devices
    }

    /// "user" = front, "environment" = back, anything else a particular camera's id.
    private static func device(for id: String) -> AVCaptureDevice? {
        let all = cameras()
        switch id {
        case "user": return all.first { $0.position == .front }
        case "environment": return all.first { $0.position == .back && $0.deviceType == .builtInWideAngleCamera }
                                 ?? all.first { $0.position == .back }
        default: return all.first { $0.uniqueID == id } ?? all.first { $0.position == .front }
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
            self.writer = nil; self.writerInput = nil; self.adaptor = nil
            self.target = url; self.paused = false; self.offset = .zero
            self.lastTime = .invalid; self.resumeGap = false; self.frames = 0
            try? FileManager.default.removeItem(at: url)
        }
    }

    func setPaused(_ value: Bool) {
        frameQueue.async {
            if self.paused && !value { self.resumeGap = true }
            self.paused = value
        }
    }

    /// Finishes the file. Calls back on the main queue with whether a video was written.
    func finishWriting(_ done: @escaping (Bool) -> Void) {
        frameQueue.async {
            self.target = nil
            guard let writer = self.writer, writer.status == .writing else {
                Diag.log("picture: no frames written")
                self.writer = nil
                return DispatchQueue.main.async { done(false) }
            }
            let count = self.frames
            self.writerInput?.markAsFinished()
            writer.finishWriting {
                Diag.log("picture: \(count) frames, \(writer.status == .completed ? "ok" : "failed \(String(describing: writer.error))")")
                DispatchQueue.main.async { done(writer.status == .completed) }
            }
            self.writer = nil; self.writerInput = nil; self.adaptor = nil
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !paused, let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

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
        if adaptor.append(pixels, withPresentationTime: stamped) { frames += 1; lastTime = time }
    }
}
