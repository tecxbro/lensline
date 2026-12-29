# Lensline architecture

The app owns one take. The widget renders a copy of the current cue. Blackmagic owns its camera, session, and recording. Lensline never opens the camera. It can consume the live monitoring stream when explicitly selected in Blackmagic. It cannot inspect the saved clip.

```mermaid
flowchart LR
    Input[iOS input route] --> Engine[AVAudioEngine tap]
    Engine --> Speech[On-device speech task]
    Speech -->|partial results| Match[ScriptFollower]
    Script[Local script] --> Match
    Match --> Cue[PromptCue]
    Cue --> Video[PromptDisplay]
    Video --> PiP[AVKit PiP]
    Cue --> Session[IslandSession]
    Session --> Widget[WidgetKit extension]
    Camera[Blackmagic Camera] --> Clip[Saved clip]
    Camera -->|Lensline Local| Receiver[SRT on loopback]
    Receiver --> Demux[MPEG-TS audio extraction]
    Demux --> Decoder[AAC to mono PCM]
    Decoder --> Speech
```

## Ownership

| Source | Responsibility |
| --- | --- |
| [LenslineApp.swift](App/LenslineApp.swift) | SwiftUI editor, preferences, scene transitions and take details |
| [Take.swift](App/Take.swift) | Main actor that owns start, stop, pause, recovery callbacks and display selection |
| [BlackmagicSetup.swift](App/BlackmagicSetup.swift) | Exports a single local streaming preset through Files |
| [CameraStream.swift](App/CameraStream.swift) | Local SRT socket lifecycle, reconnection and bounded event delivery |
| [TransportAudio.swift](App/TransportAudio.swift) | Incremental MPEG-TS parsing, program and AAC selection, ADTS frame reassembly |
| [CameraAudioDecoder.swift](App/CameraAudioDecoder.swift) | AAC-LC to mono PCM using AVAudioConverter |
| [SpeechInput.swift](App/SpeechInput.swift) | Permissions, audio route, input tap, recognizer, session notifications and buffer health |
| [ScriptFollower.swift](App/ScriptFollower.swift) | Text alignment, printed word ranges and retry policy |
| [PromptCue.swift](Shared/PromptCue.swift) | Shared value with spoken text, remaining text, preview and status |
| [IslandSession.swift](App/IslandSession.swift) and [PromptWidget.swift](Island/PromptWidget.swift) | Local Live Activity updates, cancellation and compact, minimal, expanded and Lock Screen presentations |
| [PromptDisplay.swift](App/PromptDisplay.swift) and [PiPStartup.swift](App/PiPStartup.swift) | Video frames, display readiness and bounded PiP startup |

## Blackmagic mode

Build 7 defaults to a mixable playback session and a PiP display. It skips microphone authorization, route changes and input taps. The receiver binds only to IPv4 loopback port 19873. Its worker serializes acceptance and reads, waits up to 100 ms between cancellation checks when idle, and starts with a fresh demuxer and decoder on each connection. The local stream is unencrypted and has no authentication. Other local processes could attempt to send data. Start the receiver before turning on streaming and turn streaming off before stopping Lensline.

The receiver discards video and selects the first AAC track in the first program. A format change resets the converter. The async event queue retains up to 16 recent events so the app cannot accumulate an unbounded audio backlog. The first decoded PCM buffer starts the speech task. A change of sample rate rotates the request. Stream loss cancels recognition and holds the current cue. Pausing drops audio before recognition. Stop cancels the consumer and signals the worker to close its sockets. The receiver never tries to activate a microphone as a fallback.

The same matcher and PiP renderer serve both modes. The stream path depends on iOS continuing PiP execution. No background processing entitlement is assumed from a Live Activity.

## Microphone mode

1. Start moves from idle to preparing. After permissions, Lensline activates a mixable play-and-record session. Automatic leaves route selection to iOS. The optional iPhone preference requests the built-in input once in the foreground, allows up to one second for the change and verifies the actual port. It fails if iOS supplies a different input.
2. The engine checks the input and output formats before installing a tap. The tap sends buffers to the current speech request through a locked reference. The recognizer requires on-device US English. A generation identifier rejects late callbacks. When a task ends, Lensline can rotate the speech request without restarting the engine.
3. Matching compares cumulative partial results with the previous transcript. Revisions re-evaluate the last shared word and never move the visual cursor backward. Skipping up to five tokens requires a two-word match. Larger omissions can leave the cursor behind. Only speech matches advance it. The 400 ms timer checks input and feeds video frames.
4. Lensline requests a local Live Activity by default. If unavailable, it attempts PiP. A manual switch keeps the Island until AVKit confirms startup. A failed switch leaves the Island in place. Closing the last display ends the take and can preserve an in-memory resume position.
5. Stop cancels startup, invalidates the timer, ends the activity, detaches PiP, removes audio observers and the tap, cancels speech and deactivates audio.

## Failure handling

In Microphone mode, a stopped engine or three seconds without audio buffers holds the cue. Transient failures get up to three engine retries after 0.35, 0.8 and 1.6 seconds, checked on the next tick. A compatible input returning can rearm exhausted retries. A system interruption cancels those retries. Lensline waits for a resume recommendation or foreground return. If paused, reactivation waits for Play. A PiP pause stops listening and leaves the audio category alone. No retry requests the preferred mic again.

PiP uses a sample buffer display layer with a live time range. A rendered layer, active foreground and stable eligibility are required before a start request. One silent rejection can be retried. The controller gets about six seconds to open. A renderer flush can resend the current frame without changing the script. iOS can suspend or close the window independently of microphone access.

The Island receives bounded text with no audio or transcript. Writes coalesce to the newest state. The Lock Screen presentation shows status only. The compact Island uses both sides for short cues. iOS controls expansion and refresh timing.

## Interpreting a take

Audio details retains up to 24 events in memory. Times are relative to Start. A background summary ends when Lensline returns or the take stops. It cannot identify when another app starts recording.

| Observation | What it establishes |
| --- | --- |
| Input route changes | iOS changed the port type Lensline sees. The report omits device names and identifiers. |
| Audio buffers arrive but signal is absent | No nonzero floating-point samples were observed. Silence, zeroed data and unsupported sample formats remain possible. |
| Signal continues but speech stops | The app still observed samples. Check for speech errors and whether the input contains intelligible voice. |
| Speech continues but match stops | The recognizer returned results. They may repeat or fall outside the matching window. |
| PiP paused, suspended or closed | AVKit changed playback or window state. This alone cannot establish what happened to audio. |
| All three timestamps advance | Check the saved clip independently. Only playback can confirm that the desired sound was captured. |

## Evidence and constraints

On 2026-12-29 the reported build 5 failure was loss of tracking in Blackmagic with audio and front camera errors. [Build 5 checks](https://github.com/tecxbro/lensline/actions/runs/52475941346) covered the app build and simulator logic. [Build 6](Tests/ScriptFollowerTests.swift) adds regression cases for activation after pause, route return and compact cues. Simultaneous camera video, saved audio and voice following need a physical take with mirroring disconnected. The cause of the reported failure remains open.

- Apple documents [playback mixing](https://developer.apple.com/documentation/avfaudio/avaudiosession/categoryoptions-swift.struct/mixwithothers) and [capture-session defaults](https://developer.apple.com/documentation/avfoundation/avcapturesession/configuresapplicationaudiosessiontomixwithothers). Neither guarantees independent microphone capture by two apps. [Dual route](https://developer.apple.com/documentation/avfaudio/avaudiosession/mode-swift.struct/dualroute) serves one app's session.
- [Preferred input](https://developer.apple.com/documentation/avfaudio/avaudiosession/setpreferredinput%28_%3A%29) can initiate a route change. [Audio interruptions](https://developer.apple.com/documentation/avfaudio/handling-audio-interruptions) and [hardware format validity](https://developer.apple.com/documentation/avfaudio/avaudioengine/inputnode) are separate checks.
- The [live playback range](https://developer.apple.com/documentation/avkit/avpictureinpicturesamplebufferplaybackdelegate/pictureinpicturecontrollertimerangeforplayback%28_%3A%29) describes video timing. A LIVE badge gives no microphone priority. [ActivityKit](https://developer.apple.com/documentation/activitykit/displaying-live-data-with-live-activities) offers temporary expansion. Lensline avoids repeated alerts during recording.
- [FloatText](https://floattext.com/) describes a floating window and speech tracking. Its public description does not establish how it handles simultaneous Blackmagic and external microphone recording.

## Blackmagic audio stream experiment

Research on 2026-12-29 identified a way to avoid a second microphone request. This was a proposal in build 6 and is experimental in [build 7](https://github.com/tecxbro/lensline/actions/runs/52482440052). [Build 6 passed 20 simulator tests](https://github.com/tecxbro/lensline/actions/runs/52479444359) and uses the microphone path described above.

**Existing example.** [Blackmagic Camera](https://www.blackmagicdesign.com/products/blackmagiccamera/techspecs) supports importing stream settings. Its [iOS release notes](https://apps.apple.com/us/app/blackmagic-camera/id6449580241) describe custom RTMP and SRT servers. The [bmonitor beta](https://github.com/dantearaujo/bmonitor#what-it-does) receives Blackmagic's camera feed over local Wi-Fi while the iPhone keeps the original clip. Its script follows that feed's audio on a Mac. The author reports about 0.3 seconds of monitoring delay on limited hardware. Recognition adds its own delay. This is evidence for a separate receiver only.

**Implementation.** The XML follows the [bmonitor preset format](https://github.com/dantearaujo/bmonitor/blob/main/Sources/MonitorCore/CameraAPI.swift#L72-L97) with a [loopback](https://developer.apple.com/documentation/network/ipv4address/loopback) address and a dedicated port. The app uses Haivision SRT and [Apple Speech](https://developer.apple.com/documentation/speech/sfspeechaudiobufferrecognitionrequest). It needs no bmonitor installation, remote control, or HTTP server.

**Development checks on 2026-12-29.** Using the same Swift receiver, parser and decoder on macOS with SRT 1.5.7, two consecutive 1080p30 HEVC test streams carried 48 and 44.1 kHz stereo AAC. The receiver observed 160 and 148 nonzero PCM buffers respectively. The test process bound only to 127.0.0.1. These synthetic signals validate the audio path up to decoded samples. They say nothing about the camera app accepting the destination, iOS suspension, transcription accuracy or the saved clip.

**Conditions for proceeding.** Confirm that the phone can receive the stream while Blackmagic is foreground, that audio keeps arriving after Record, that the original clip retains the selected input and recording settings, and that pauses and restarts track speech with usable latency. Measure heat and battery impact. Reject this approach if the stream replaces local recording, causes a route change, or stops in the background. Island-only execution needs separate validation. A Live Activity by itself does not run the app's receiver.
