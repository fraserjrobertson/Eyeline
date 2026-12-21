import UIKit

enum MoveMode: String, Codable, CaseIterable { case scroll, listen }
enum ReadingLine: String, Codable, CaseIterable { case top, upper, middle }
/// Which parts of a script marked up for camera and voiceover to show.
enum ScriptParts: String, Codable, CaseIterable { case all, camera, voiceover }
enum ScreenOrientation: String, Codable, CaseIterable { case auto, portrait, landscape }
enum Ink: String, Codable, CaseIterable {
    case white, yellow, green
    var color: UIColor {
        switch self {
        case .white: .white
        case .yellow: UIColor(red: 1, green: 0.88, blue: 0.3, alpha: 1)
        case .green: UIColor(red: 0.49, green: 1, blue: 0.69, alpha: 1)
        }
    }
    var name: String { rawValue.capitalized }
}

/// Everything the presenter can set, saved between launches.
struct PrompterSettings: Codable, Equatable {
    var speed = 5.0              // 1–20; scrolls at speed × 12 points a second
    var size = 40.0              // text size in points, 20–140
    var lineSpacing = 1.4        // 1.1–2.2
    var width = 100.0            // per cent of the screen, 40–100
    var ink = Ink.white
    var countdown = 3            // seconds; 0 is off
    var mirror = false
    var flip = false
    var orientation = ScreenOrientation.auto
    var externalMirror = false
    var cameraID = "user"        // "user" (front), "environment" (back) or a camera's id
    var cameraShown = true
    var mode = MoveMode.scroll
    var smart = true             // sort headings, speakers and directions
    var showDirections = true
    var readingLine = ReadingLine.top
    var eyeContact = false
    var parts = ScriptParts.all
    var soundTiming = 0.0         // ms; fine-tunes recorded sound later (+) or earlier (−), on top of the built-in correction
    var phoneMic = false          // Mac or iPad: connect an iPhone running the app, as a remote (and mic)
    var phoneSound = true         // …and use its mic
    var voiceCleanUp = false      // Apple's voice processing: less echo, background noise and hum
    var hardwareButtons = true    // iPhone: Camera Control, volume buttons and AirPods record and play

    init() {}

    // Any setting missing from an older save keeps its default.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = PrompterSettings()
        speed = try c.decodeIfPresent(Double.self, forKey: .speed) ?? d.speed
        size = try c.decodeIfPresent(Double.self, forKey: .size) ?? d.size
        lineSpacing = try c.decodeIfPresent(Double.self, forKey: .lineSpacing) ?? d.lineSpacing
        width = try c.decodeIfPresent(Double.self, forKey: .width) ?? d.width
        ink = (try? c.decodeIfPresent(Ink.self, forKey: .ink)) ?? d.ink
        countdown = try c.decodeIfPresent(Int.self, forKey: .countdown) ?? d.countdown
        mirror = try c.decodeIfPresent(Bool.self, forKey: .mirror) ?? d.mirror
        flip = try c.decodeIfPresent(Bool.self, forKey: .flip) ?? d.flip
        orientation = (try? c.decodeIfPresent(ScreenOrientation.self, forKey: .orientation)) ?? d.orientation
        externalMirror = try c.decodeIfPresent(Bool.self, forKey: .externalMirror) ?? d.externalMirror
        cameraID = try c.decodeIfPresent(String.self, forKey: .cameraID) ?? d.cameraID
        cameraShown = try c.decodeIfPresent(Bool.self, forKey: .cameraShown) ?? d.cameraShown
        mode = (try? c.decodeIfPresent(MoveMode.self, forKey: .mode)) ?? d.mode
        smart = try c.decodeIfPresent(Bool.self, forKey: .smart) ?? d.smart
        showDirections = try c.decodeIfPresent(Bool.self, forKey: .showDirections) ?? d.showDirections
        readingLine = (try? c.decodeIfPresent(ReadingLine.self, forKey: .readingLine)) ?? d.readingLine
        eyeContact = try c.decodeIfPresent(Bool.self, forKey: .eyeContact) ?? d.eyeContact
        parts = (try? c.decodeIfPresent(ScriptParts.self, forKey: .parts)) ?? d.parts
        soundTiming = try c.decodeIfPresent(Double.self, forKey: .soundTiming) ?? d.soundTiming
        phoneMic = try c.decodeIfPresent(Bool.self, forKey: .phoneMic) ?? d.phoneMic
        phoneSound = try c.decodeIfPresent(Bool.self, forKey: .phoneSound) ?? d.phoneSound
        voiceCleanUp = try c.decodeIfPresent(Bool.self, forKey: .voiceCleanUp) ?? d.voiceCleanUp
        hardwareButtons = try c.decodeIfPresent(Bool.self, forKey: .hardwareButtons) ?? d.hardwareButtons
    }

    static func load() -> PrompterSettings {
        guard let data = UserDefaults.standard.data(forKey: "settings"),
              let s = try? JSONDecoder().decode(PrompterSettings.self, from: data) else { return PrompterSettings() }
        return s
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: "settings") }
    }
}
