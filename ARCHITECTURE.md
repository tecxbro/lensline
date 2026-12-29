# Lensline architecture · build 8

[ScriptScreen](App/LenslineApp.swift) keeps the existing script, display and mic preferences. One new source preference defaults to Microphone. Selecting Blackmagic link requires an explicit action in the setup sheet. [Take](App/Take.swift) owns the visible state and lifecycle of one take on the main actor.

```mermaid
flowchart LR
    Mic[iOS input] --> Engine[AVAudioEngine tap]
    Engine --> Speech[Local Apple Speech]
    Camera[Blackmagic Camera] --> Clip[Blackmagic clip]
    Camera -->|SRT on loopback| Receiver[MPEG-TS → AAC → PCM]
    Receiver --> Speech
    Control[Lensline camera control] -->|HTTPS on loopback| Camera
    Local[Lensline capture session] -->|Native audio samples| Speech
    Local -->|Audio and video| Writer[Local MOV in Files]
    Speech --> Match[ScriptFollower]
    Match --> Cue[PromptCue]
    Cue --> Display[Inline preview or PiP]
    Cue --> Island[Optional Live Activity]
```

## Blackmagic link

1. [SpeechInput](App/SpeechInput.swift) requests speech access, sets a mixable playback session for PiP, then starts [CameraStream](App/CameraStream.swift). There is no mic tap, camera input, preferred route or background mic fallback in this path. The listener binds IPv4 loopback only on port 19873.
2. The handoff requires a listening socket, active PiP and background entry. The foreground camera app needs time to bring up its server. Lensline retries transient connection failures for up to 20 attempts, with 600 ms between attempts and a three-second resource timeout. A completed or failed handoff consumes that Start.
3. [CameraControl](App/CameraControl.swift) uses only `https://127.0.0.1:4444/control/api/v1/`. Its ephemeral client declines redirects and pins the self-signed local certificate on first contact for the take. This does not authenticate the first process listening on that port. No LAN discovery, persistent credentials or system-wide trust change is involved.
4. Require control and monitoring access, idle stream, no recording, a video format and an audio source. Read the existing platform into memory. A missing Lensline service (HTTP 404) triggers upload of [the fixed local XML](App/BlackmagicSetup.swift). Require one matching server. Never delete an existing service. Check for intervening changes, select the verified service and immediately before start read back platform, server, profile, exact loopback URL and empty credentials. Unknown responses fail closed. A race remains between the last read and the separate start request. This is why automatic control is opt-in.
5. Check format and input again after start. A change cancels the attempt and asks the user to inspect settings. Lensline never writes recording, format, mic or gain controls. Checks cannot prevent an internal camera app setting change. They cannot establish that the clip sounds clean.
6. The SRT worker uses nonblocking sockets and waits up to 100 ms at idle. [TransportAudio](App/TransportAudio.swift) extracts AAC ADTS from MPEG-TS and drops video. [CameraAudioDecoder](App/CameraAudioDecoder.swift) downmixes AAC-LC mono or stereo at 44.1 or 48 kHz for recognition. The newest 16 events are retained. Disconnection or a three-second buffer stall holds the cue. The first usable PCM starts speech. A rate change rotates the request. No connection is inferred from a pause. PiP pause drops audio and keeps control polling alive.
7. While the link is running, read recording state at about 750 ms intervals plus request time. A recording-to-idle transition ends the take's stream. A very short recording may be missed. A missing feed for over 12 seconds before recording ends the attempt. If control fails during healthy audio, preserve the feed. When the user returns or closes PiP, attempt cleanup even after cancellation.
8. Before stopping, verify ownership and that the camera is no longer recording. Confirm idle before restoring the prior platform, then verify restoration. The prior response may contain private stream settings, so it stays in memory and is discarded afterwards. If the camera leaves the foreground, iOS suspends Lensline, or the app terminates, cleanup may fail. Check Live Stream and platform in Blackmagic. The local SRT socket is unencrypted and unauthenticated. Another local process could send samples. There is no fallback to an external address.

## Direct microphone

The foreground app activates a mixable play-and-record session. Automatic follows the selected route. An explicit built-in preference is requested once and checked after settling. The engine requires valid hardware and client formats. Its input tap appends buffers through a locked request reference. A stalled engine or three seconds without callbacks holds the cue. The foreground retry policy allows delays of 0.35, 0.8 and 1.6 seconds. System interruption blocks retries. On iOS 27 the app observes deactivation and resumption recommendations, with legacy interruption handling on earlier versions. Recovery never starts a new engine while away. A healthy engine can rotate speech requests without changing routing. The app cannot make another recorder accept a second input client.

## In-app camera

[LocalRecorder](App/LocalRecorder.swift) uses one foreground AVCaptureSession, a front wide camera and the system audio input. Video and audio data outputs use a serial queue. Native audio sample buffers go to the speech request and the writer. The preview and prompt are views outside the recording. AVAssetWriter starts its clock at the first valid video timestamp, skips earlier audio, and keeps original sample times. Portrait video uses the camera connection's orientation. Writer settings come from the configured outputs.

Stop, interruption or leaving the app ends capture. A finite background task covers file finalization. Both tracks must have accepted samples and the writer must complete before moving the unique MOV from temporary storage into Documents. If the move fails the user can immediately share the temporary movie. Device testing is required for camera startup, orientation, speech latency, routing, dropped frames, sync and sound.

## Speech and display

[ScriptFollower](App/ScriptFollower.swift) receives cumulative partial results from an on-device-only US English request. A generation token discards obsolete callbacks. Revisions re-evaluate the last shared word. A two-word anchor can recover a short omission of up to five tokens. Only transcript matches advance the cursor. Each new request starts at the existing position.

[PromptDisplay](App/PromptDisplay.swift) renders the spoken prefix and next cue into BGRA frames. [PiPStartup](App/PiPStartup.swift) checks a rendered layer, foreground state and stable eligibility. A silent rejection can be retried once within a bounded startup window. The 400 ms timer checks health and re-enqueues frames, without moving the script. The delegate advertises live content with an infinite range. AVKit owns transport controls. An interruption warning now appears even when a second cue is present.

[IslandSession](App/IslandSession.swift) coalesces updates to the bounded [PromptCue](Shared/PromptCue.swift). [The widget](Island/PromptWidget.swift) uses both compact sides, an expanded view and a status-only Lock Screen view. The user controls expansion. An active Island remains until a requested PiP switch succeeds.

## Diagnostics

Up to 80 events stay in memory until the next take. The waveform button opens the log and a system share sheet. Times are relative to Start. The background summary records the last nonzero float sample, last speech result and last advancing match since leaving Lensline. A dash means no observation. Control polling is sampled evidence of recording state.

| Observation | Interpretation |
| --- | --- |
| Check HTTP Server | The local endpoint could not be reached or trusted. Check the server setting and the logged error code. Same-device service binding remains unverified. |
| Camera HTTP error or API unavailable | Unsupported endpoint, schema or permission. Do not start a public stream to compensate. |
| Stream connected without camera audio | Transport connected. Check for AAC decoding errors or stalled packets. |
| Signal without speech | Samples were nonzero. Intelligible input and working recognition remain separate questions. |
| Speech without match | Results repeated or diverged from the script. |
| PiP suspended or closed | AVKit changed window state. This alone says nothing about microphone ownership. |
| Camera reports recording and matches advance | Compare timestamps, then inspect the saved clip for audio and video quality. |
| Check Live Stream | Stop any remaining stream in Blackmagic and check the selected platform. |

See [research](RESEARCH.md) for evidence boundaries and [the phone checklist](README.md#try-blackmagic-camera).
