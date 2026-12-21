import AVFoundation
import SwiftUI

/// The three heights of the controls: just the handle and status, the main controls, or every setting.
struct SheetHeights {
    let screen: CGFloat, bottom: CGFloat
    var peek: CGFloat { 50 + bottom }
    var compact: CGFloat { 50 + 76 + 96 + 6 + bottom }
    var full: CGFloat { max(compact + 120, screen * 0.88) }
    func height(_ s: Prompter.Sheet) -> CGFloat { s == .peek ? peek : s == .compact ? compact : full }
}

/// The controls, in a sheet you swipe up for every setting and down to tuck away (like Maps or Music).
struct ControlsSheet: View {
    @Environment(Prompter.self) private var p
    let heights: SheetHeights
    @State private var drag: CGFloat = 0
    @State private var dragging = false

    var body: some View {
        let base = heights.height(p.sheet)
        let raw = base - drag
        // Past either end the sheet still moves, but only a little (it rubber-bands)
        let h = raw < heights.peek ? heights.peek - (heights.peek - raw) * 0.25
              : raw > heights.full ? heights.full + (raw - heights.full) * 0.25 : raw

        VStack(spacing: 0) {
            VStack(spacing: 0) {
                Capsule().fill(.secondary).frame(width: 36, height: 5)
                    .frame(maxWidth: .infinity).frame(height: 22)
                    .contentShape(Rectangle())
                    .onTapGesture { cycle() }
                    .accessibilityLabel("Controls")
                    .accessibilityValue(p.sheet == .full ? "All settings" : p.sheet == .compact ? "Main controls" : "Hidden")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { cycle() }
                Text(p.status)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(height: 22)
                if h > heights.peek + 30 {
                    TransportRow().frame(height: 76)
                }
            }
            .contentShape(Rectangle())
            .gesture(sheetDrag)

            if h > heights.peek + 60 {
                SlidersRow().frame(height: 96).padding(.bottom, 6)
            }
            if h > heights.compact + 30 {
                SettingsForm()
                    .transition(.opacity)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: 640)
        .frame(maxWidth: .infinity)
        .frame(height: h, alignment: .top)
        .background(alignment: .top) {
            UnevenRoundedRectangle(topLeadingRadius: 26, topTrailingRadius: 26)
                .fill(.regularMaterial)
                .frame(height: h + 200)   // runs on under the bottom edge when rubber-banding
        }
        .clipShape(UnevenRoundedRectangle(topLeadingRadius: 26, topTrailingRadius: 26))
        .shadow(color: .black.opacity(0.35), radius: 16, y: -2)
    }

    private var sheetDrag: some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .onChanged { v in drag = v.translation.height; dragging = true; p.scheduleHide() }
            .onEnded { v in
                let now = heights.height(p.sheet) - v.translation.height
                let projected = heights.height(p.sheet) - v.predictedEndTranslation.height
                let order: [Prompter.Sheet] = [.peek, .compact, .full]
                var best = order.min { abs(heights.height($0) - projected) < abs(heights.height($1) - projected) } ?? .compact
                // A quick flick always moves at least one step
                if best == p.sheet, abs(v.predictedEndTranslation.height - v.translation.height) > 60,
                   let i = order.firstIndex(of: p.sheet) {
                    let step = v.predictedEndTranslation.height < v.translation.height ? 1 : -1
                    best = order[max(0, min(2, i + step))]
                }
                _ = now
                withAnimation(.snappy(duration: 0.32)) { p.sheet = best; drag = 0 }
                dragging = false
                Haptics.play("light")
            }
    }

    private func cycle() {
        withAnimation(.snappy) { p.sheet = p.sheet == .peek ? .compact : p.sheet == .compact ? .full : .compact }
    }
}

// MARK: - Main controls

private struct RoundButton: View {
    let symbol: String
    let label: String
    var tint: Color = .white
    var on = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(on ? .black : tint)
                .frame(width: 48, height: 48)
                .background(on ? AnyShapeStyle(.white) : AnyShapeStyle(.white.opacity(0.12)), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct TransportRow: View {
    @Environment(Prompter.self) private var p

    var body: some View {
        HStack(spacing: 0) {
            RoundButton(symbol: "camera.fill", label: "Camera", on: p.cameraOn) { p.setCamera(!p.cameraOn) }
            Spacer()
            RoundButton(symbol: "backward.end.fill", label: "Back to start") { p.restart() }
            Spacer()
            Button { p.toggle(); Haptics.play("light") } label: {
                Image(systemName: playSymbol)
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(.black)
                    .frame(width: 64, height: 64)
                    .background(.white, in: Circle())
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(playLabel)
            Spacer()
            HStack(spacing: 8) {
                RoundButton(symbol: p.recording == .recording ? "pause.fill" : "record.circle", label: recLabel,
                            tint: .red) { p.toggleRecording() }
                if p.recording != .off {
                    RoundButton(symbol: "stop.fill", label: "Stop recording") { p.stopRecording() }
                        .transition(.scale.combined(with: .opacity))
                }
            }
            Spacer()
            RoundButton(symbol: "slider.horizontal.3", label: "Settings", on: p.sheet == .full) {
                withAnimation(.snappy) { p.sheet = p.sheet == .full ? .compact : .full }
            }
        }
        .padding(.horizontal, 18)
        .animation(.snappy, value: p.recording)
    }

    private var playSymbol: String {
        if p.countdown != nil { return "xmark" }
        if p.playing { return "pause.fill" }
        return p.listening ? "mic.fill" : "play.fill"
    }
    private var playLabel: String {
        if p.countdown != nil { return "Cancel countdown" }
        if p.playing { return "Pause" }
        return p.listening ? "Start listening" : "Play"
    }
    private var recLabel: String {
        switch p.recording {
        case .off: "Record"
        case .recording: "Pause recording"
        case .paused: "Resume recording"
        }
    }
}

struct SlidersRow: View {
    @Environment(Prompter.self) private var p

    var body: some View {
        @Bindable var p = p
        VStack(spacing: 4) {
            HStack(spacing: 12) {
                Text("Speed").font(.subheadline).frame(width: 52, alignment: .leading)
                Slider(value: $p.settings.speed, in: 1...20, step: 1)
                    .accessibilityLabel("Scroll speed")
                Text("\(Int(p.settings.speed))").font(.subheadline.monospacedDigit()).frame(width: 30, alignment: .trailing)
            }
            .disabled(p.listening)
            .opacity(p.listening ? 0.4 : 1)
            .frame(height: 44)
            HStack(spacing: 12) {
                Image(systemName: "textformat.size.smaller").frame(width: 52, alignment: .leading)
                    .accessibilityHidden(true)
                Slider(value: sizeBinding, in: 20...140, step: 1) { editing in if !editing { p.setSize(pendingSize ?? p.settings.size) } }
                    .accessibilityLabel("Text size")
                Text("\(Int(pendingSize ?? p.settings.size))").font(.subheadline.monospacedDigit()).frame(width: 30, alignment: .trailing)
            }
            .frame(height: 44)
        }
        .padding(.horizontal, 20)
    }

    // The text is laid out again when you let go of the size slider, not at every step.
    @State private var pendingSize: Double?
    private var sizeBinding: Binding<Double> {
        Binding(get: { pendingSize ?? p.settings.size }, set: { pendingSize = $0 })
    }
}

// MARK: - All settings

struct SettingsForm: View {
    @Environment(Prompter.self) private var p
    @State private var showMic = false

    var body: some View {
        @Bindable var p = p
        Form {
            Section {
                Picker("Text moves by", selection: Binding(get: { p.settings.mode }, set: { p.setMode($0) })) {
                    Text("Scroll").tag(MoveMode.scroll)
                    Text("Listen").tag(MoveMode.listen)
                }
                .pickerStyle(.segmented)
                Picker("Countdown", selection: $p.settings.countdown) {
                    Text("Off").tag(0); Text("3 seconds").tag(3); Text("5 seconds").tag(5); Text("10 seconds").tag(10)
                }
                Toggle("Eye contact", isOn: $p.settings.eyeContact)
                Picker("Reading line", selection: $p.settings.readingLine) {
                    Text("Top").tag(ReadingLine.top); Text("Upper third").tag(ReadingLine.upper); Text("Middle").tag(ReadingLine.middle)
                }
                .disabled(p.settings.eyeContact)
            } header: { Text("Reading") } footer: {
                Text("Listen follows your voice, and Record starts the text moving. Eye contact keeps the line you’re reading just under the camera with the next four below it, and the rest of the script small underneath.")
            }

            Section {
                if !p.sections.isEmpty {
                    Menu {
                        ForEach(Array(p.sections.enumerated()), id: \.offset) { i, s in
                            Button((i < 9 ? "\(i + 1). " : "") + s.title) { p.jump(toSection: i) }
                        }
                    } label: {
                        LabeledContent("Jump to") { Image(systemName: "chevron.up.chevron.down").foregroundStyle(.secondary) }
                    }
                    .foregroundStyle(.primary)
                }
                if p.hasModes {
                    Picker("Show", selection: $p.settings.parts) {
                        Text("Everything").tag(ScriptParts.all)
                        Text("On camera only").tag(ScriptParts.camera)
                        Text("Voiceover only").tag(ScriptParts.voiceover)
                    }
                }
                Toggle("Sort headings and directions", isOn: $p.settings.smart)
                Toggle("Show directions and notes", isOn: $p.settings.showDirections)
                Button("Edit Script") { p.edit() }
            } header: { Text("Script") } footer: {
                if p.hasModes { Text("This script marks which parts are to camera and which are voiceover, so you can record each in one go.") }
            }

            Section("Text") {
                HStack(spacing: 12) {
                    Text("Line spacing")
                    Slider(value: $p.settings.lineSpacing, in: 1.1...2.2, step: 0.1)
                    Text(String(format: "%.1f", p.settings.lineSpacing)).monospacedDigit().foregroundStyle(.secondary)
                        .frame(width: 36, alignment: .trailing)
                }
                HStack(spacing: 12) {
                    Text("Width")
                    Slider(value: $p.settings.width, in: 40...100, step: 5)
                    Text("\(Int(p.settings.width))%").monospacedDigit().foregroundStyle(.secondary)
                        .frame(width: 48, alignment: .trailing)
                }
                Picker("Colour", selection: $p.settings.ink) {
                    ForEach(Ink.allCases, id: \.self) { Text($0.name).tag($0) }
                }
            }

            Section {
                Picker("Camera", selection: Binding(get: { p.settings.cameraID }, set: { p.chooseCamera($0) })) {
                    if p.cameras.isEmpty {
                        Text("Front").tag("user"); Text("Back").tag("environment")
                    } else {
                        if !p.cameras.contains(where: { $0.id == p.settings.cameraID }) {
                            Text(p.settings.cameraID == "environment" ? "Back" : "Front").tag(p.settings.cameraID)
                        }
                        ForEach(p.cameras, id: \.id) { Text($0.name).tag($0.id) }
                    }
                }
                Toggle("Show on screen", isOn: $p.settings.cameraShown)
                Button("Video effects…") { CameraController.showEffectsPanel() }
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    LabeledContent("Effects on", value: CameraController.shared.effectsSummary())
                }
                if UIDevice.current.userInterfaceIdiom == .phone {
                    Toggle("Record with buttons", isOn: $p.settings.hardwareButtons)
                }
                Stepper(value: $p.settings.soundTiming, in: -300...300, step: 10) {
                    LabeledContent("Sound timing", value: p.settings.soundTiming == 0 ? "In step"
                                   : "\(Int(abs(p.settings.soundTiming))) ms \(p.settings.soundTiming < 0 ? "earlier" : "later")")
                }
            } header: { Text("Camera") } footer: {
                Text("Video effects opens Apple’s panel for Portrait (blurred background), Studio Light (a lit face) and Center Stage. They’re recorded in the video. Some only work at lower camera sizes, so turning one on may drop the recording from 4K to 1080p. \(UIDevice.current.userInterfaceIdiom == .phone ? "Record with buttons: while the camera is on, the Camera Control button, volume down or a press on your AirPods starts recording, and again stops and saves it. Volume up plays and pauses the text. " : "")When hidden, the camera keeps recording behind the text. If your lips and voice don’t quite match in a recording, use Sound timing: if the sound comes after your lips move, make it earlier. Some mics delay sound in a way the phone can’t measure.")
            }

            Section {
                Toggle("Voice clean-up", isOn: $p.settings.voiceCleanUp)
                if p.settings.voiceCleanUp {
                    Button("Mic mode…") { AVCaptureDevice.showSystemUserInterface(.microphoneModes) }
                }
            } header: { Text("Sound") } footer: {
                Text(p.settings.voiceCleanUp
                     ? "Takes out echo, background noise and hum, as in FaceTime. Mic mode lets you choose Voice Isolation, which keeps only your voice, or Wide Spectrum, which keeps the room too. Check Sound timing after turning this on."
                     : "Voice clean-up takes out echo, background noise and hum, as in FaceTime. Leave it off for the mic’s natural sound.")
            }

            if Prompter.canUsePhoneMic {
                Section {
                    Toggle("Connect iPhone", isOn: $p.settings.phoneMic)
                    if p.settings.phoneMic {
                        LabeledContent("iPhone", value: RemoteMicReceiver.shared.phone ?? "Waiting…")
                        Toggle("Use its mic", isOn: $p.settings.phoneSound)
                    }
                } header: { Text("iPhone remote") } footer: {
                    Text("Open Teleprompter on your iPhone and tap Use as remote and mic in its Settings. Its buttons then play, pause and record here, and with Use its mic on it hears you for Listen and recordings. Both need Wi-Fi or Bluetooth on.")
                }
            } else {
                Section {
                    Button("Use as remote and mic") { showMic = true }
                } header: { Text("Mac remote") } footer: {
                    Text("Play, pause and record Teleprompter on your Mac or iPad from this iPhone, and use its mic there. Turn on Connect iPhone in the Mac’s Settings first.")
                }
                .fullScreenCover(isPresented: $showMic) { RemoteMicView() }
            }

            Section {
                Picker("Orientation", selection: $p.settings.orientation) {
                    Text("Auto-rotate").tag(ScreenOrientation.auto); Text("Portrait").tag(ScreenOrientation.portrait)
                    Text("Landscape").tag(ScreenOrientation.landscape)
                }
                Toggle("Mirror", isOn: $p.settings.mirror)
                Toggle("Flip upside down", isOn: $p.settings.flip)
                if p.displayConnected { Toggle("Mirror external display", isOn: $p.settings.externalMirror) }
            } header: { Text("Screen") } footer: { Text("Mirror and Flip are for glass teleprompter rigs.") }

            Section {} footer: {
                Text("Keyboard: Space or Page Down to play and pause · ↑ ↓ speed · ← → nudge · 1–9 sections · R record and pause · Esc edit")
            }
        }
        .scrollContentBackground(.hidden)
    }
}
