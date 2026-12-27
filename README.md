# Eyeline

A better teleprompter. The script sits over the camera picture, follows your voice, and keeps the line you're reading right under the lens, so you look at the viewer instead of off to one side. Records straight to Photos. Runs on iPhone, iPad and Mac, and an iPhone can act as remote and mic for the Mac.

Built because the teleprompter apps I tried either scrolled at their own pace or had me staring away from the camera. Not a developer: it was built with AI (Claude Code), one annoyance at a time. Try a build, say what felt wrong, ask for the fix. The commit history keeps that order, and the tags mark each version.

(It started life as "Teleprompter", which is why the Xcode project still has that name.)

## What it does

**Reading**
- **Scroll mode:** moves the text at a set speed.
- **Listen mode:** follows your voice using Apple's on-device speech recognition.
  - The highlight runs two words ahead of what was recognised, to make up for the recogniser's delay.
  - The text glides through each line at your pace and eases to a stop when you pause.
- **Spoken commands:** "prompter" followed by back, restart, next, previous, bigger, smaller or stop.
- **Eye contact:** keeps the line you're reading just under the camera, with the next four below it. A dimmed map of the whole script sits underneath; tap it to jump.
- **Script import:** opens text and PDF files. It keeps on-camera and voiceover parts apart, shows reading notes, and can show only the on-camera parts.

**Recording**
- **Format:** HEVC .mov at the sharpest size the camera offers, up to 4K, with Apple's video stabilisation.
- **Sound timing:** sound is lined up with the picture using the times each was captured, plus a 25 ms correction measured on a real recording. A setting adjusts it further.
- **Pause and resume:** pauses are cut from the file, so the video runs on without gaps.
- **Voice clean-up:** the voice processing FaceTime uses, with Apple's panel for Voice Isolation and Wide Spectrum.
- **Video effects:** Apple's panel for Portrait, Studio Light and Center Stage. The camera drops from 4K to a size that can show an effect while it's on.

**Devices**
- **Mac:** runs through Mac Catalyst and works with the built-in camera, webcams and Continuity Camera.
- **iPhone as remote and mic for the Mac:** play, pause, back to start, record and stop. The phone's sound is clock-matched to the Mac's camera.
- **iPhone buttons:** Camera Control, volume down or an AirPods press starts and stops recording; volume up plays and pauses the text.
- **External displays:** mirroring, and flip for glass teleprompter rigs.

## How it got here

| Version | What changed |
|---|---|
| 1.1 | A web page (`teleprompter.html`) with recording, Listen and eye contact |
| 1.2 | A native camera, for Apple's video stabilisation, inside a web view |
| 2.0 | Rewritten as a fully native SwiftUI and UIKit app |
| 2.x | PDF script import, five eye-contact lines, recording sync tuned against real takes, Listen lead and smoothing, the Mac version, the iPhone as mic and remote, and HEVC up to 4K |
| 3.0 | Voice clean-up and mic modes |
| 3.1 | Video effects |
| 3.2 | Recording with the iPhone's buttons |

**What testing changed**
- **Sound sync:** recordings were checked against the app's own log of when each frame and each piece of sound was captured. That showed the sound was early and by how much, which became the 25 ms correction.
- **Apple's newer speech recogniser:** tried for Listen and measured against the current one at real speaking pace. It was more accurate but sent words in one-second bursts, slower than the original, which sends each word within about half a second. So it's in the code but switched off.
- **Crashes:** fixed from the crash reports copied off the phone. Restarting the search for the Mac crashed MultipeerConnectivity. Later, SwiftUI threw away the remote's connection code while a message for it was still arriving.

## Code

All the Swift files are in `Teleprompter/Teleprompter/`.

- **Interface**
  - `TeleprompterApp.swift` and `Screens.swift`: the app and its screens.
  - `ControlsSheet.swift`: the controls and settings sheet.
- **Reading**
  - `Prompter.swift`: playback, Listen, recording and settings.
  - `PrompterCanvas.swift`: draws and moves the text.
  - `Script.swift`, `ScriptImport.swift` and `PDFReader.swift`: script parsing and import.
  - `SpeechListener.swift`: speech recognition, using SFSpeechRecognizer, with an optional SpeechAnalyzer path.
- **Camera and sound**
  - `CameraController.swift`: camera, format choice, effects and writing the picture.
  - `Microphone.swift`: the one shared microphone, with recovery when iOS stops it.
  - `Recorder.swift`: joins picture and sound, lines them up and saves to Photos.
- **Other devices**
  - `RemoteMic.swift`: the iPhone as remote and mic for the Mac, over MultipeerConnectivity.
  - `ExternalDisplay.swift`: external screens.
- **Support**
  - `Settings.swift`: saved settings.
  - `Diag.swift`: a diagnostic log, written to a file and to the system log.

## Running it

1. Open `Teleprompter/Teleprompter.xcodeproj` in Xcode.
2. Choose your iPhone or **My Mac** and press Run. You need your own development team set under Signing.

Requirements:
- iOS 17 or later.
- Voice clean-up and video effects need recent iOS and macOS.
- Recording with the iPhone's buttons needs iOS 17.2. AirPods camera control isn't offered in the EU.

Broken? Better idea? Let me know.
