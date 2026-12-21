import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @State private var p = Prompter.shared
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Group {
            if p.running { PrompterScreen() } else { SetupScreen() }
        }
        .environment(p)
        .preferredColorScheme(.dark)
        .onChange(of: phase) { _, now in if now == .background { p.backgrounded() } }
    }
}

// MARK: - Writing the script

struct SetupScreen: View {
    @Environment(Prompter.self) private var p
    @State private var importing = false
    @State private var showHelp = false
    @FocusState private var editing: Bool

    private static var types: [UTType] {
        var t: [UTType] = [.plainText, .text, .rtf, .pdf]
        if let docx = UTType("org.openxmlformats.wordprocessingml.document") { t.append(docx) }
        if let md = UTType(filenameExtension: "md") { t.append(md) }
        return t
    }

    var body: some View {
        @Bindable var p = p
        NavigationStack {
            ZStack(alignment: .topLeading) {
                TextEditor(text: $p.script)
                    .focused($editing)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 12)
                if p.script.isEmpty {
                    Text("Paste or type your script, or open a file.")
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 17).padding(.top, 8)
                        .allowsHitTesting(false)
                }
            }
            .background(Color(.systemBackground))
            .navigationTitle("Teleprompter")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button { importing = true } label: { Label("Open File", systemImage: "doc") }
                    Button { showHelp = true } label: { Label("Tips", systemImage: "questionmark.circle") }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Start") { editing = false; p.start() }
                        .buttonStyle(.borderedProminent)
                        .disabled(p.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { editing = false }
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: Self.types) { result in
                if case .success(let url) = result { p.importFile(url) }
            }
            .sheet(isPresented: $showHelp) { HelpView() }
            .overlay(alignment: .bottom) { ToastView().padding(.bottom, 24) }
        }
    }
}

struct HelpView: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section("Formatting") {
                    tip("**bold**  *italic*  __underline__  ==highlight==", "Mark words in your script")
                    tip("/  and  //", "A breath, and a longer pause")
                }
                Section("Sorted for you") {
                    tip("INTRO  or  # Intro", "Headings become sections you can jump to")
                    tip("HOST:", "Speaker names get a coloured tag")
                    tip("[PAUSE]  (smile)  SFX: applause  CUT TO:", "Directions show smaller, and Listen skips them")
                    tip("Note: …   01:30", "Notes and timings too")
                }
                Section("While reading") {
                    tip("Tap", "Play and pause. While listening or recording, a tap shows the controls instead")
                    tip("Swipe left or right", "Change the speed")
                    tip("Pinch", "Change the text size")
                    tip("Swipe the controls", "Up for every setting, down to tuck them away")
                }
                Section("Listen") {
                    tip("“Prompter, back”", "Also: restart, next, previous, bigger, smaller, stop")
                }
            }
            .navigationTitle("Tips")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }

    private func tip(_ example: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(example).font(.callout.monospaced()).foregroundStyle(.primary)
            Text(text).font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Reading

struct PrompterScreen: View {
    @Environment(Prompter.self) private var p

    var body: some View {
        GeometryReader { geo in
            let heights = SheetHeights(screen: geo.size.height + geo.safeAreaInsets.bottom, bottom: geo.safeAreaInsets.bottom)
            ZStack(alignment: .bottom) {
                Color.black.ignoresSafeArea()
                if p.cameraOn {
                    CameraPreview().ignoresSafeArea()
                    if p.settings.cameraShown { Color.black.opacity(0.5).ignoresSafeArea() }
                }
                // Everything the presenter reads, so Mirror and Flip turn it all together
                ZStack {
                    CanvasView().ignoresSafeArea()
                    if let n = p.countdown {
                        Color.black.opacity(0.6).ignoresSafeArea()
                        Text("\(n)")
                            .font(.system(size: min(geo.size.width, geo.size.height) * 0.4, weight: .bold, design: .rounded))
                            .contentTransition(.numericText(countsDown: true))
                            .accessibilityLabel("Starting in \(n)")
                    }
                }
                .scaleEffect(x: p.settings.mirror ? -1 : 1, y: p.settings.flip ? -1 : 1)

                VStack(spacing: 8) {
                    Spacer()
                    ToastView()
                    HStack {
                        MicBadge()
                        Spacer()
                        RecBadge()
                    }
                    .padding(.horizontal, 14)
                }
                .padding(.bottom, heights.height(p.sheet == .full ? .compact : p.sheet) + 10)
                .allowsHitTesting(false)

                ControlsSheet(heights: heights)
            }
            .ignoresSafeArea(edges: .bottom)
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .background(KeyboardShortcuts())
    }
}

struct CanvasView: UIViewRepresentable {
    func makeUIView(context: Context) -> PrompterCanvas { Prompter.shared.canvas }
    func updateUIView(_ uiView: PrompterCanvas, context: Context) {}
}

struct CameraPreview: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView { CameraController.shared.previewView }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

struct ToastView: View {
    @Environment(Prompter.self) private var p
    var body: some View {
        if let text = p.toastText {
            Text(text)
                .font(.subheadline.weight(.medium))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule())
                .padding(.horizontal, 24)
                .transition(.opacity.combined(with: .scale(scale: 0.95)))
                .id(text)
                .accessibilityHidden(true)   // already announced to VoiceOver
        }
    }
}

struct MicBadge: View {
    @Environment(Prompter.self) private var p
    @State private var flash = false
    var body: some View {
        if p.listening && p.playing && p.micState != .off {
            let live = p.micState == .live
            HStack(spacing: 6) {
                Circle().fill(live ? Color.green : Color.orange).frame(width: 8, height: 8)
                    .scaleEffect(flash ? 1.6 : 1)
                Text(live ? "Listening" : "Reconnecting…").font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .onChange(of: p.heard) {
                withAnimation(.easeOut(duration: 0.1)) { flash = true }
                withAnimation(.easeIn(duration: 0.25).delay(0.1)) { flash = false }
            }
        }
    }
}

struct RecBadge: View {
    @Environment(Prompter.self) private var p
    var body: some View {
        if p.recording != .off {
            let paused = p.recording == .paused
            let m = p.recSeconds / 60, s = p.recSeconds % 60
            HStack(spacing: 6) {
                Circle().fill(paused ? Color.orange : Color.red).frame(width: 9, height: 9)
                Text((paused ? "PAUSED " : "REC ") + "\(m):" + String(format: "%02d", s))
                    .font(.caption.weight(.bold).monospacedDigit())
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel((paused ? "Recording paused at " : "Recording, ") + "\(m) minutes \(s) seconds")
        }
    }
}

/// Hardware keyboard: Space or Page Down to play and pause, arrows for speed and nudging,
/// 1–9 for sections, R to record and pause, Esc to edit.
struct KeyboardShortcuts: View {
    @Environment(Prompter.self) private var p
    var body: some View {
        ZStack {
            key(" ") { p.toggle() }
            key(.pageDown) { p.toggle() }
            key(.upArrow) { p.setSpeed(p.settings.speed + 1) }
            key(.downArrow) { p.setSpeed(p.settings.speed - 1) }
            key(.leftArrow) { p.nudge(-60) }
            key(.rightArrow) { p.nudge(60) }
            key(.pageUp) { p.nudge(-300) }
            key("r") { p.toggleRecording() }
            key(.escape) { p.edit() }
            ForEach(1..<10) { n in key(KeyEquivalent(Character("\(n)"))) { p.jump(toSection: n - 1) } }
        }
        .opacity(0)
        .accessibilityHidden(true)
    }

    private func key(_ k: KeyEquivalent, _ action: @escaping () -> Void) -> some View {
        Button("", action: action).keyboardShortcut(k, modifiers: [])
    }
}
