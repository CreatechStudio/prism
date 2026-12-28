# Unsung

A macOS 26 menu bar and window app (SwiftUI, Swift 6, Apple silicon only) that taps another app's audio, splits it into six stems on the GPU a few seconds behind real time, and plays its own mix. It began as CreatechStudio's fork of mattfalconer/prism: `origin` is ours, `upstream` is the original. Never push to `upstream`.

It was called Prism up to 1.1.10. The bundle ID (`com.createchstudio.prism`), the model and log folders, the signing certificate, the Sparkle key and the code's own names (`PrismModel`, the `Prism/` folder and scheme) keep the old name: installed copies depend on the first ones, and nobody sees the rest. The GitHub repository moved from `CreatechStudio/prism` to `CreatechStudio/unsung`. Copies up to 1.1.10 still look for updates at the old address, which GitHub redirects, so never make a new repository called `prism` there: that would cut them off. The app inside the update zip must stay `Prism.app`, or copies up to 1.1.9 refuse the update as improperly signed: they had another bundle ID, so Sparkle can only find the new app by its name.

## Where things are

| Path | What it does |
|---|---|
| `Prism/Sources/Main.swift` | Entry point. Also the command-line tools: `--bench`, `--live-test`, `--perf-report` |
| `Engine/PrismModel.swift` | Turning on and off, sources, playing files, rebuilding the engine. Owns the classes below and passes word between them. Also `LatencyMode` |
| `Engine/Mixer.swift` | The faders and presets, and the gains they make. `Stem` and `Preset` |
| `Engine/SongSaver.swift` | Which songs to save, as what and where. Also Save Now, for files |
| `Engine/ModelInstaller.swift` | Running the first-run download, and its progress |
| `Engine/LiveEngine.swift` | Tap → ring buffer → worker (model) → ring buffer → real-time mixer |
| `Engine/BeatFinder.swift` | Following the tempo and the bars through what the beat model hears. `Beat` |
| `Engine/Metronome.swift` | The metronome's controls, and `Clicker`, which plays the clicks, live and in saved files |
| `Engine/CountVoice.swift` | The Mac's own voice saying "one" to "eight", for counting in the singing |
| `Engine/SongRecorder.swift` | Saving live audio song by song. `MixWriter` writes the files, `Song` names them |
| `Engine/FileStream.swift` | Reading audio files, for playing and for Save Now |
| `Engine/NowPlaying.swift` | What's playing. Spotify and Music: their notifications, plus AppleScript for transport and state. Other apps: `SystemPlayer` |
| `Engine/SystemPlayer.swift` | What any other app says it's playing, through `NowPlayingHelper/` |
| `NowPlayingHelper/` | The little library that asks macOS, from inside the Mac's own perl |
| `Engine/MeetingMicrophone.swift` | The microphone for meetings: turning it on and off, and sending it the mix |
| `Engine/MusicVolume.swift` | Keeping Music's original out of screen sharing |
| `Engine/Lyrics.swift` | Which song and line is being heard (`LyricsTimeline`), and moving the lyrics to it |
| `Engine/LyricsSources.swift` | Finding lyrics: Music's cache first, then LRCLIB |
| `Engine/Sources.swift` | `AudioSource` and what the source menu lists |
| `Engine/AudioTool.swift` | Pointing out apps that take over sound too, such as SoundSource. The list of them is here |
| `Engine/ModelLocation.swift` | Downloading, checking and converting the model |
| `Audio/` | Core Audio: the process tap, property helpers, ring buffer. `OutputWatcher` notices a new output device or sample rate |
| `Audio/MicrophoneHelper.swift` | The process behind the meeting microphone (`--microphone`) |
| `Audio/EchoCanceller.swift` | Taking the mix from the speakers back out of your voice |
| `UI/PrismPanel.swift` | The whole panel, shown in both the window and the menu bar |
| `UI/MetronomeRow.swift` | The metronome under the stems, and its corrections |
| `UI/SaveView.swift` | The save button and its popover |
| `UI/LyricsPane.swift` | The window: the panel, the lyrics beside it (drawn by MelismaKit), and the pin and faders in its corner |
| `UI/CoverView.swift` | The cover that takes the panel's place when the controls are hidden |
| `UI/LoginItem.swift` | Open at Login |
| `Resources/*.xcstrings` | The Chinese translations |
| `Tests/` | The app's tests |
| `Promo/` | Tools for the launch film, compiled only with `PRISM_PROMO=PROMO` |
| `Packages/StemSeparation` | BS-Roformer on MLX, streaming, the PyTorch checkpoint reader, and Beat This! with its weights |
| `docs/appcast.xml` | The live Sparkle update feed. Pushing it to `main` offers the update to everyone |

`Engine/`, `Audio/`, `UI/` and `Promo/` are under `Prism/Sources/`; `Resources/`, `Tests/` and `NowPlayingHelper/` are under `Prism/`.

## How it behaves

- Types are `MainActor` by default (`SWIFT_DEFAULT_ACTOR_ISOLATION`), so anything used off the main actor is marked `nonisolated`.
- A pinned window is above ordinary panels, so open file choosers with `runOnTop()`, not `runModal()`.
- The main window can only be resized while the lyrics are open. `MainWindow` holds its size fixed whenever it changes that itself, then lets go: a window that can be resized ignores a new ideal size.
- `MelismaStage` must get its `lyricsFrame` in the same layout pass as its size (`LyricsPane` uses a `GeometryReader`). If the frame comes later, AppKit takes the gap around it for fixed margins, SwiftUI may keep that as the smallest size, and the words are cut off when the window gets narrower. It only happens now and then.
- Gains act at the speaker end, so presets and faders are heard at once. `Preset.gain(of:)` (saved files) and `Mixer.gains(for:)` (listening) must agree.
- Original plays the dry mix (`bypass`), not the sum of the stems.
- Custom presets, `saveVersions` (preset IDs), `chosenApps`, `source`, `mode`, `hidesOriginal` (on by default), `offersMicrophone` and `voice` (your own microphone, which the helper reads too) are in UserDefaults. Whether to save (`saving`) deliberately isn't: Unsung asks at every launch.
- The bundle ID was `com.mattfalconer.Prism` up to 1.1.9. `Main.importOldSettings` copies the settings from there on the first launch; macOS asks for the permissions again.
- Song changes arrive seconds before their audio leaves the model. `SongRecorder` lines them up by input frame, and keeps a song only if it was heard from the start.
- Music's notifications carry no position, so a seek in Music is only seen by asking (`nowPlaying.checkPosition()`, every 2 s while Unsung is on). Missing one makes the song's natural end look like a skip, which drops its last seconds.
- Apple's lyrics come from Music's own cache (`~/Library/Caches/com.apple.Music/Cache.db`), which isn't documented and may change with any macOS update. Then Unsung falls back to LRCLIB, where `VideoTitle` finds the song in a video's title.
- Music only opens its cache as it starts. If a cleaning app deletes it after that, there are no Apple lyrics until Music is opened again (`AppleLyrics.isCacheGone`), and all Unsung can do is say so.
- Apple times lyrics to the stereo mix. The Dolby Atmos one can run later, by the `lyricOffset` in the lyrics file. Music doesn't say which is playing, but Atmos always streams at 768 kbps.
- Only Spotify and Music say exactly what they're doing (`supportsTransport`), so only they are held on pause and saved song by song. Other apps' songs (`followsSongs`) are known well enough for the title, cover, lyrics and buttons; each stretch of their sound is one recording.
- macOS tells only its own programs what's playing (MediaRemote, since 15.4). So `SystemPlayer` runs `/usr/bin/perl` with `libNowPlayingHelper.dylib` loaded. It isn't documented and may end with any macOS update; then other apps just have no songs. It hears about one app at a time: the last to start playing.
- A tap's mute only reaches the speakers. Every other tap, and ScreenCaptureKit, still gets the original, whatever the mute behaviour or output device (measured on macOS 27.4). What they get is after the app's own volume, which is why `MusicVolume` turns Music down to 2 and `LiveEngine.turnedUp` makes up for it. Music's gain is exactly (volume − 1) / 99; Spotify's hasn't been measured.
- The meeting microphone is a public tap in a public aggregate device, made by a second Unsung process that Unsung starts with `--microphone`. It needs its own process because a tap can't tell two sounds of one process apart. The mix goes to it through a pipe, and when that closes, it takes the device away and ends.
- That device needs a real device's clock (`kAudioAggregateDeviceClockDeviceKey`): without it, Lark hears nothing and switches back. And it outlives a process that's killed, and so does the tap, so the helper removes old ones before it makes its own.
- A tap takes in every new process with the bundle ID of one it had (`isProcessRestoreEnabled`, on by default). The helper has Unsung's own, so a muted tap left behind silenced Unsung for good, with nothing in the log. It's turned off there; keep it that way. Unmuted taps on Unsung still hear it then, so check with a microphone.
- Don't use Apple's voice processing for the echo: it turns down every other app by about 9 dB. `EchoCanceller` only takes out Unsung's mix; other people's voices from the speakers are left to the meeting app.
- Lark sometimes restarts the Mac's audio service, which destroys every tap and device. The helper makes its own again; `LiveEngine` has nothing for that yet.
- Whoever reads a tap needs the audio-capture permission, so the meeting app does too. Without it there's silence and no error.
- Anything that taps the whole Mac has to leave out `AudioObjects.isOurs`, or the microphone's sound comes round again. While the microphone is in use, it has to leave out the meeting apps too (`MeetingMicrophone.users`), or the others hear themselves. Core Audio doesn't list a tap's device among those an app is using, so every app that's taking in sound counts.
- An app's sound may come from a helper with an unrelated bundle ID (WebKit's GPU process, say). `ProcessTap.processes` also matches by responsible process, through a private API looked up with `dlsym`.
- Responsive and Balanced plans remember (`StreamingPlan.settling`): the time attention's keys and values from earlier chunks are kept, in 8 bits, and only new frames are computed. Studio, files and Save Now start from scratch every chunk. Keep a remembering plan's chunks the same size, or MLX can't reuse its buffers.
- `--bench` compares with an offline separation. A stem that's nearly silent in the song gets a terrible SDR from errors nobody can hear, so look at `instr` and the stems that are really there.
- After an MLX failure there's no result to read, and trying crashes: `ChunkSeparator` checks for an error first and gives back silence.
- Beats are only looked for while the metronome is on or songs are saved with it. They're sent after the sound they belong to, by output frame, and `drop()` forgets them when that sound is thrown away.
- `BeatFinder` marks a beat `isClear` only once four in a row agree, and `Clicker` plays no others: silence is better than a wrong click.
- Counting in goes by the bars, not by the lyrics: the last whole bar before the singing is counted, so it always agrees with the accents. `Lyrics` works out when that is and `Clicker` decides which bar.
- Clicks and the counting go into a saved file once the song is over, so that a correction made halfway counts for all of it. `Lyrics` tells `SongRecorder` where the singing begins by input frame, again and again, because Music's position is a guess at first.
- Quitting ends with `_exit` in an `atexit` handler: otherwise C++ takes MLX's globals apart while the worker still uses them, which crashed about every other time.
- `rebuild()` replaces the engine and cuts off the song being saved, so avoid needless ones.

## Languages

English and Chinese (`zh-Hans`, `zh-Hant`), following the system. There's no setting for it, on purpose.

- Text in a SwiftUI literal is translated by itself; a plain `String` needs `String(localized:)`. Add both translations to `Localizable.xcstrings`: `TranslationTests` fails if one is missing, but can't see text that isn't in the catalog. `xcodebuild -exportLocalizations` lists everything that should be.
- Show `Preset.name`. `Preset.title` stays in English because it names the saved files.
- Names of system settings must match Apple's own; look them up in the `.loctable` files under `/System/Library`.
- To see a test copy in Chinese, open it with `--args -AppleLanguages "(zh-Hans)"`.

## The model

- About 700 MB from python-audio-separator's GitHub release, the only source. It must match the SHA-256 in `ModelLocation`, then it's converted to `~/Library/Application Support/Prism/Models/BS-Roformer-SW.safetensors`.
- Two conversions of the same model differ in their bytes (the header's order varies), so never compare the converted file's hash or exact size. The weights alone are always `weightBytes`.
- To move to a new model, change `source`, `digest`, `downloadBytes` and `weightBytes`, and **give the converted file a new name**: the app only checks that the file exists. A different architecture also needs a new config in `StemSeparation`.

The metronome's model, Beat This! `small0`, is in the app: `BeatThis-small0.safetensors` is its checkpoint in half precision, with the names of its weights changed to match `BeatThis.swift`.

## Build and test

`Prism.xcodeproj` is generated and not in git: run `xcodegen generate` in `Prism/` after adding or removing files.

Build test copies under another bundle ID. The installed Unsung is probably running; a second copy with the same ID quits at once, and would share its settings.

```sh
cd Prism && xcodegen generate
xcodebuild -project Prism.xcodeproj -scheme Prism -configuration Debug -derivedDataPath ../.build/Dev \
  PRODUCT_BUNDLE_IDENTIFIER=com.createchstudio.prismdev build -quiet
open -g -n ../.build/Dev/Build/Products/Debug/Unsung.app --args --on
```

- Afterwards: quit it, `defaults delete com.createchstudio.prismdev`, and delete `.build/Dev`.
- To test the first-run download, set `PRISM_MODEL_DIR` to an empty folder. The normal folder is shared with the installed app.
- After changing anything `Promo/` uses, build once more with `PRISM_PROMO=PROMO`.
- Run the tests with the same command, `test` in place of `build`. They compile the app's sources instead of running inside the app, use `Echo` in place of the model and `TestDevice` in place of the speakers, and make no sound. Don't make a `PrismModel` in them: it talks to the real players and speakers.
- `--bench <audio>` checks the model without playing a sound.
- A test copy needs its own audio-capture permission before it can hear another app.

## Releasing

1. In `Prism/project.yml`, raise `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` (the build number must be new). Commit as `Version 1.1.4 (6)`.
2. `scripts/release.sh` builds, signs and packages into `dist/`, then **quits the running app and replaces `/Applications/Unsung.app`, removing an old `Prism.app`**.
3. Write the notes: plain paragraphs and `- ` bullets only, because `appcast.py` understands nothing else. Copy the shape of the last release's, including its closing paragraph about macOS 26 and Open Anyway. Keep the file outside the repository.
4. `scripts/publish.sh notes.md` pushes `main`, makes the GitHub release, then adds it to `docs/appcast.xml` and pushes that. It needs a clean tree.

- `gh` is a 1Password alias on the release Mac. Scripts don't inherit aliases, so `publish.sh` loads `~/.config/op/plugins.sh`; do the same in any new script that uses `gh`, and always pass `-R CreatechStudio/unsung`.
- If publishing stops halfway, don't start again from the top. See what exists (`gh release view`, the feed) and run only the steps that are left.
- Signing uses the "Prism Self-Signed" certificate and the Sparkle key (account `prism`), both in the login Keychain. The app isn't notarized.

## Style

Interface text and comments are plain English: short sentences that say why, not what. Commits are one line in the same voice. Update `README.md` when behaviour changes.
