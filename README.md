# Lensline

An iPhone teleprompter that colors the words you speak in green. Paste an English script and press **Start prompt**. Silence holds your place. Lensline uses Apple's on-device speech recognizer. It has no account, API keys, server, or timed scrolling.

**Blackmagic Camera compatibility remains unverified.** A successful build or visible prompt cannot confirm that the recorded clip has sound. Build 6 adds input routing, interruption recovery, and a local record of what Lensline observed during the take.

## Use it

1. Allow microphone and speech recognition access. The phone needs on-device US English recognition.
2. Leave **Lensline mic** on **Automatic** initially. **iPhone mic** requests the built-in input and can change the system route. Check Blackmagic's input again after switching.
3. Choose **Dynamic Island** for short cues. Touch and hold for two lines. Choose **Picture in Picture** for a movable two-line window. Wait for it to open before switching apps.
4. Read the script. Stop in Lensline when finished. If the window closes unexpectedly, the original script can resume from the last matched word in the same app session.

The app saves your script and display and mic preferences locally. It keeps no audio files or transcript history. A Live Activity can show the current cue on the Island. Stop it before handing the phone to someone else.

## Check a Blackmagic take

Use the physical phone with [iPhone Mirroring disconnected](https://support.apple.com/en-us/120421). Apple restricts camera and microphone access while mirroring.

- Record a short clip in Blackmagic alone to establish that the camera and chosen mic work. Then start Lensline, switch to Blackmagic, confirm the input and meters, and press Record.
- Read a line, pause for several seconds, then read the next line. Check that highlighting stops and resumes with your voice during the recording. Play back the saved clip and check the voice and video separately.
- Return to Lensline and tap the waveform. **Audio details** shows route changes, interruptions, PiP events, and the last signal, recognition result, and script match while away. A dash means that event wasn't observed. The report clears on the next take. See [how to interpret a failure](ARCHITECTURE.md#interpreting-a-take).

## Build

Open [Lensline.xcodeproj](Lensline.xcodeproj) with Xcode 27 and the iOS 27 SDK or newer. The app targets iOS 16.0 and the Live Activity extension targets iOS 16.2. A TestFlight install needs neither a USB cable nor a local copy of Xcode.

For an unsigned iPhone build from the repository root, run

```sh
xcodebuild -project Lensline.xcodeproj -scheme Lensline \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath "$PWD/DerivedData/LocalBuild" CODE_SIGNING_ALLOWED=NO build
```

The product is in `DerivedData/LocalBuild/Build/Products/Release-iphoneos/Lensline.app`. Distribution requires signing both the app and its embedded extension. For project configuration changes, edit [project.yml](project.yml) and run `xcodegen generate`. Normal Swift edits require no regeneration.

[CI](.github/workflows/ios.yml) compiles for a generic iPhone, checks packaging and runs [Swift tests](Tests/ScriptFollowerTests.swift) in a simulator. It cannot validate third-party audio routing. See [architecture and evidence](ARCHITECTURE.md).
