# Lensline

Paste an English script and tap **Start**. The default microphone mode follows spoken words in a movable Picture in Picture window. A pause holds the cue. Speech recognition requires on-device US English support. There is no account, key, subscription, timed scrolling or online recognition fallback.

**Build 8 is an experiment.** No physical iPhone take has established that Blackmagic Camera can record clean audio while Lensline follows speech on the same phone. Microphone mode can compete with another recorder. Use the separate **Blackmagic link** experiment for a camera take.

## Try Blackmagic Camera

1. On a trusted network, open Blackmagic Camera 3.4 or newer. Under **Settings → Network Access → HTTP Server**, enable the server. Keep the default encrypted connection. Check **Remote Camera Control → Camera Available for → Control and Monitor**. Leave Live Stream off. Disconnect other controllers.
2. In Lensline, tap **Microphone → Blackmagic link… → Use Blackmagic link** once. Paste a short script and tap **Start**. Allow speech recognition and wait for the floating prompt.
3. Open Blackmagic. Lensline attempts to configure a stream to this phone automatically. Check the front camera, format, selected mic and meter. Say the first line and wait for green words before recording. If the link fails or the settings changed, stop the test.
4. Tap **Record** in Blackmagic. Read another line, pause for three seconds, then finish. Stop recording and stay in Blackmagic until **Take complete**. Verify Live Stream is off. Turn off HTTP Server when finished.
5. Play the saved clip. Compare sync, volume and quality with a Blackmagic-only take. Repeat with the DJI Mic Mini receiver selected in Blackmagic. Verify each route separately.

The server setting may allow other devices on your network to control the camera. Lensline only contacts loopback. The camera selects a destination and starts streaming in separate requests. Never change destinations or use another controller during the test. If you leave early, PiP closes, or you see **Check Live Stream**, check the camera directly, stop any remaining stream and check the previous platform. Streaming can change the camera format or add load. An existing active recording or broadcast blocks setup.

### Sample script

> Today I’m testing my camera.
> My voice moves these words.
> Now I’ll take a breath.
> And here is the last line.

## Record without a camera link

Choose **Microphone → Record in Lensline** (or open the current source menu), paste the script, hold the phone upright and tap **Record**. Allow camera, mic and speech access. Stay in Lensline. Tap **Stop**, then **Share last movie** or open **Files → On My iPhone → Lensline**. This uses Lensline’s own front camera capture and shares audio with recognition. It does not offer Blackmagic’s camera controls. Check a short take before relying on it.

## Microphone and Dynamic Island

Choose **Microphone** for reading or rehearsal. **Automatic** follows the iOS input. **iPhone mic** explicitly requests a route change and may affect other apps. Picture in Picture is the default on a fresh installation. Dynamic Island is optional. Touch and hold the Island to expand it. If input stops, return to Lensline. A closed prompt can offer to resume the same script from the last matched word.

## Diagnose on the phone

Tap the waveform in Lensline to read or share **Audio details** before starting another take. The log includes the build, iOS version, input type, interruptions, speech and PiP events. It omits the script, transcript, device names, stream keys and raw audio. See [diagnostics](ARCHITECTURE.md#diagnostics) and [research and limitations](RESEARCH.md).

The script and preferences remain in app storage. Build 7's stream selection never authorizes automatic camera control. Only **Record in Lensline** saves a movie in this app. The link adds a reusable Lensline Local SRT service in Blackmagic. Neither recording mode uploads footage to Lensline.

## Build

Use [Lensline.xcodeproj](Lensline.xcodeproj) with Xcode 27.2 and iOS SDK 27.2 as configured in [CI](.github/workflows/ios.yml). Minimum targets are iOS 16.0 for Lensline and 16.2 for the widget. Edit [project.yml](project.yml) and run XcodeGen when regenerating the project.

```sh
xcodebuild -project Lensline.xcodeproj -scheme Lensline \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath "$PWD/DerivedData/LocalBuild" CODE_SIGNING_ALLOWED=NO build
gh workflow run ios.yml --ref fix/pip-startup
```

CI builds an unsigned device IPA, validates packaging, and runs the [tests](Tests) in a simulator. TestFlight requires an Apple distribution archive, signing for both targets and an App Store Connect upload. This repository has no such workflow. The unsigned artifact cannot be installed from TestFlight.

The checked-in [SRT framework](Vendor/CSRT.xcframework) uses [Haivision SRT 1.5.7](https://github.com/Haivision/srt/tree/v1.5.7) under [MPL 2.0](App/SRT-License.txt). To regenerate, move the existing framework aside and use [Scripts/build-srt.sh](Scripts/build-srt.sh) on a Mac with CMake 3.31 and Xcode.
