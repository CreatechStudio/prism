<p align="center"><img src="design/icon.png" width="128" alt="Unsung"></p>

# Unsung

English · [简体中文](README.zh-Hans.md)

Take the vocals out of anything.

Unsung is a realtime stem-splitter for Mac, allowing you to take vocals out of any audio, as it plays. Turn the singer off in Spotify, Apple Music, YouTube or any app, and keep the song.

**[Download Unsung for Mac](https://github.com/CreatechStudio/unsung/releases/latest/download/Unsung.dmg)** · macOS 26 or later · Apple silicon

Unsung is made by Createch Intelligence and was called Prism up to version 1.1.10. It began as a fork of [Matt Falconer's Prism](https://github.com/mattfalconer/prism), and adds saving songs, opening audio files and lyrics that keep time with what you hear. It isn't notarized by Apple, so the first time macOS refuses to open it, go to System Settings › Privacy & Security and choose Open Anyway.

**Unsung doesn't work alongside audio control apps such as SoundSource or FineTune.** They may play the original over its mix. While Unsung is on, quit them, or exclude both Unsung and the app you're listening to in their settings; with All Mac Audio, only quitting them helps. Unsung points out the ones it knows when they're open.

## Presets

- **Original:** the song as recorded.
- **Instrumental:** everything except the vocals.
- **Karaoke:** the vocals turned down to a faint guide, so you can sing the lead.
- **A Cappella:** only the vocals.
- **Rhythm:** only the drums and bass.

Every stem also has its own level, mute and solo. Save Mix keeps yours as a preset, for listening and for saving songs; Control-click it to delete it.

## Metronome

Turn on Metronome under the stems, and Unsung finds the beat of whatever is playing and clicks along, with a higher click on the first beat of each bar. It follows the tempo as it changes, and stays quiet while it isn't sure. Drag to set how loud the clicks are.

It can get a song wrong, most often by hearing it twice as fast or slow, or by starting the bar on another beat. The button beside it corrects that: the time signature, half or double tempo, and where the bar begins, all for the song that's playing, and the timing of the clicks for every song.

In the same place, Count In the Singing has a voice count the last bar before the singing starts, and again after a long break: one, two, three, four, as musicians hear it in their earphones. It needs the song's timed lyrics, so it works wherever Unsung finds those.

## Saving songs

Each time it opens, Unsung asks whether to save songs: every one, just this one, or none. To change that later, click the save button at the bottom of the panel, where you can also tick what to save: Instrumental, Karaoke, A Cappella, Rhythm or your own presets. Songs go to `Music/Unsung` (`Music/Prism` if that folder is already there), or a folder you choose, as Apple Lossless files in a folder per song.

- **Spotify and Apple Music:** each song is saved under its title once Unsung has heard it from start to finish. A song you joined partway or skipped around in isn't saved; Just This One offers to start it over.
- **Other apps:** Unsung can't be sure where a song begins and ends, so each stretch of sound is saved under the time it started.
- **Audio files:** drop a file on the window, or choose Open Audio File… in the source menu, to play it through Unsung, and Save Now to split the whole file at once.

Tick Add the Metronome to save them with the clicks, and with the counting if that's on, as files of their own with `+ Metronome` in their names. Corrections you make while a song plays count for all of it.

Unsung never replaces a file it has already saved.

## Lyrics

Unsung plays a few seconds behind, so the lyrics in Music run ahead of what you hear. Click the speech bubble at the top of the panel for lyrics that keep time with Unsung, beside it in the window. From the menu bar's panel, the lyrics get the window to themselves; the faders in its top corner bring in the rest. Click a line to jump to it. If you scroll away without clicking, they go back to the line you're hearing after a few seconds.

With the lyrics open, drag the window's edges to give them more room or less. Unsung remembers the size for next time.

- **Apple Music:** Unsung shows Apple's own lyrics, timed to the word, once Music has fetched them. If they don't appear, open the lyrics in Music. After a cleaning app such as CleanMyMac has cleared the caches, quit Music and open it again.
- **Other apps, or when Apple's aren't there:** the lyrics come from [LRCLIB](https://lrclib.net), a public collection. An ⓘ in the corner says so, because the words or their timing may be wrong.

This works with any app that tells macOS what it's playing, as most music apps and browsers do: if Control Center shows the song, so does Unsung, with its cover and buttons to pause and skip. For a video, Unsung finds the song in the title, and allows for a few seconds' difference in length. When several apps play at once, macOS only says what the last one to start is playing.

With the lyrics open, click the faders in the window's top corner to put the controls away. The song's cover takes their place, and the same button brings them back.

## Keeping the window on top

Click the pin in the window's top corner to keep the window above other apps, and again to let it go. In the menu beside it, tick Show Only Lyrics While on Top to leave just the lyrics while it's pinned; unpin it to get the rest back.

## Screen sharing

When you share your screen with sound, the other side gets the original as well as Unsung's mix: macOS lets Unsung silence the original at your speakers, but not in what other apps record. There are two ways around that.

**In a meeting, whatever app you play from:** turn on Offer a Microphone for Meetings in the ⋯ menu, then choose Unsung Microphone as the microphone in the meeting. It carries your voice, from the microphone chosen in System Settings or under Your Microphone in the ⋯ menu, and Unsung's mix a little quieter under it. Choose None there to leave your voice out and send only the mix. Share your screen without its sound, or the original goes along again.

- On speakers, Unsung takes its own music out of what your microphone hears. It needs a second or two to learn your room, and headphones still work better.
- Turn on the meeting app's setting for music or original sound if it has one. Otherwise it may take the music for noise and remove it.
- The meeting app may ask to record your Mac's audio. Allow it: without that, the microphone is silent.
- The others hear only the source you chose in Unsung. Choose All Mac Audio for several apps at once: the meeting app is left out of it, so nobody hears themselves. The music stops for a few seconds when you join.
- If the meeting is in a browser, play the music from another app or browser. Unsung can't tell the two apart within one.
- If Lark can't find a microphone just after you join, give it a minute or two. There's no need to let it restart the Mac's audio.
- Unsung only listens to your own microphone while an app is using this one. When you quit Unsung it goes away, so choose another in the meeting first.

**With Apple Music, also when you share the sound:** Unsung holds Music's own volume almost at zero and makes up for it, so you hear no difference and the original all but disappears from the recording. To leave Music's volume alone, turn off Keep Music's Original Out of Screen Sharing in the ⋯ menu. Turning that off, or quitting Unsung, puts Music's volume back.

## Good to know

- Unsung works with Spotify, Apple Music, YouTube, TIDAL, Deezer, Amazon Music, Safari and Chrome, any other app you pick with Choose App… in the source menu, or every sound your Mac makes with All Mac Audio.
- It needs a one-time 700 MB download to split music. After that it works offline, and nothing you play is uploaded. With the lyrics or the metronome's options open, or while it counts in the singing, Unsung may send LRCLIB a song's title, artist, album and length to look them up. In a browser, that's the title of whatever video is playing, unless it's 20 minutes or longer. It checks for updates once a day.
- It plays a few seconds behind the original: about 2 seconds (Responsive), 4 (Balanced) or 8 (Studio).
- Closing the window leaves Unsung playing from the menu bar. To clear it from the Dock as well, turn on Hide Dock Icon When Window Is Closed in the ⋯ menu; Open Main Window in the same menu, or after a right-click on the menu bar icon, brings both back.
- Unsung is in English and Chinese, Simplified and Traditional, and follows the Mac's language. Saved files keep their English names, so Unsung finds them again in any language.

## How it works

- Unsung taps the chosen app's audio (or the whole Mac's) with a Core Audio process tap, which mutes the original while Unsung plays its own mix.
- `Packages/StemSeparation` splits the stream into six stems on the GPU with MLX: BS-Roformer, run a few seconds behind real time by `StreamingSeparator`. In Responsive and Balanced the model remembers what it made of the last six seconds instead of going over them again, so it can work in shorter steps.
- The mixer applies the preset and each stem's level, mute and solo, and plays the result.
- The metronome listens to the same few seconds ahead with [Beat This!](https://github.com/CPJKU/beat_this), a small model that comes with Unsung, and follows the tempo and the bars through what it hears.
- On first run Unsung downloads the public BS-Roformer SW checkpoint (699 MB), checks its SHA-256 and converts it to MLX weights in `~/Library/Application Support/Prism/Models`.

## Build it yourself

You need a Mac with Apple silicon, macOS 26, Xcode 26 with the Metal Toolchain (`xcodebuild -downloadComponent MetalToolchain`) and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
git clone https://github.com/CreatechStudio/unsung
cd unsung/Prism
xcodegen generate
open Prism.xcodeproj
```

Then run: no Apple Developer account is needed. The first time Unsung listens to an app, macOS asks for permission to capture its audio.

To run the tests, press ⌘U. They play no sound and need no model.

`Packages/StemSeparation` is a standalone Swift package. Its tests that need the model read file paths from environment variables; see the top of `StemSeparationTests.swift`.

## Licence

Unsung is free software under the GNU General Public License v3.0; see [`LICENSE`](LICENSE). Credits for the code it builds on are in [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).

## Community

[LINUX DO](https://linux.do/)
