# Lensline

An iPhone teleprompter that colors the words you speak in green. Paste an English script and press **Start prompt**. Silence holds your place. Lensline uses Apple's on-device speech recognizer. It has no account, API keys, cloud backend, or timed scrolling.

## Blackmagic on one iPhone

Build 7 defaults to **Blackmagic**. The phone receives the camera's local audio and video stream, discards video, and matches speech on device. Lensline requests speech recognition only in this mode. No Mac, Wi-Fi receiver, or streaming account is required. **This is experimental.** Blackmagic accepting a same-device destination, continued PiP execution, and the sound on the saved recording still need a physical take.

### Set up once

1. In Lensline, tap **Set up Blackmagic on this iPhone → Save Lensline preset**. Save the XML file under **On My iPhone**.
2. In Blackmagic Camera, open **Settings → Live Stream → Platform → Import Stream Settings** and choose that file. Select **Lensline Local**. Leave Live Stream off until the prompt opens.

### Record

1. Paste your script in Lensline. Choose **Blackmagic** and tap **Start prompt**. Allow speech recognition. Wait for the floating window.
2. Open Blackmagic and verify **Lensline Local** is the selected platform **before** turning on Live Stream. A different destination may broadcast publicly. The supplied preset uses only `srt://127.0.0.1:19873`.
3. When the waiting message clears, speak a line and check the highlight. Select the intended camera mic, check the meter, then tap **Record** separately. Check the saved clip after a short take.
4. Stop recording and turn off Live Stream before closing the prompt. Closing Lensline cannot turn off Blackmagic's stream.

**Waiting for Blackmagic** means there is no active connection. **Waiting for audio** means the receiver has connected but has no current decodable audio. The receiver expects AAC-LC mono or stereo at 44.1 or 48 kHz. The normal recording format and stream format may differ. No automatic switch to a microphone or timed scroll occurs.

## Microphone mode

Choose **Microphone** to use the original voice follower without the stream. This mode offers Dynamic Island and PiP.

1. Allow microphone and speech recognition access. The phone needs on-device US English recognition.
2. Leave **Lensline mic** on **Automatic** initially. **iPhone mic** requests the built-in input and can change the system route. Check Blackmagic's input again after switching.
3. Choose **Dynamic Island** for short cues. Touch and hold for two lines. Choose **Picture in Picture** for a movable two-line window. Wait for it to open before switching apps.
4. Read the script. Stop in Lensline when finished. If the window closes unexpectedly, the original script can resume from the last matched word in the same app session.

The app saves your script and display and mic preferences locally. It keeps no audio files or transcript history. A Live Activity can show the current cue on the Island. Stop it before handing the phone to someone else.

## Check a Blackmagic take

Use the physical phone with [iPhone Mirroring disconnected](https://support.apple.com/en-us/120421). Apple restricts camera and microphone access while mirroring.

- Record a short clip in Blackmagic alone to establish that the camera and chosen mic work. Then follow the recording steps above with the same mic.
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

[CI](.github/workflows/ios.yml) compiles for a generic iPhone, checks packaging and runs [Swift tests](Tests) in a simulator. It cannot validate third-party audio routing. See [architecture and evidence](ARCHITECTURE.md).

### Streaming dependency

The checked-in static [SRT framework](Vendor/CSRT.xcframework) is built from [Haivision SRT 1.5.7](https://github.com/Haivision/srt/tree/v1.5.7) under the [MPL 2.0](App/SRT-License.txt). The iPhone and simulator builds use the same upstream source. To regenerate, move the existing framework aside and run [Scripts/build-srt.sh](Scripts/build-srt.sh) from a Mac with CMake 3.31 and Xcode. CMake is unnecessary for a regular build.
