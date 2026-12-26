<p align="center"><img src="docs/media/icon-512.png" width="128" alt="Prism"></p>

# Prism

Take the vocals out of anything.

Prism is a realtime stem-splitter for Mac, allowing you to take vocals out of any audio, as it plays. Turn the singer off in Spotify, Apple Music, YouTube or any app, and keep the song.

**[Download Prism for Mac](https://github.com/CreatechStudio/prism/releases/latest/download/Prism.dmg)** · macOS 26 or later · Apple silicon

This is CreatechStudio's fork of [Matt Falconer's Prism](https://github.com/mattfalconer/prism). It adds saving songs, opening audio files and lyrics that keep time with Prism. It isn't notarized by Apple, so the first time macOS refuses to open it, go to System Settings › Privacy & Security and choose Open Anyway.

## Presets

- **Original:** the song as recorded.
- **Instrumental:** everything except the vocals.
- **Karaoke:** the vocals turned down to a faint guide, so you can sing the lead.
- **A Cappella:** only the vocals.
- **Rhythm:** only the drums and bass.

Every stem also has its own level, mute and solo. Save Mix keeps yours as a preset, for listening and for saving songs; Control-click it to delete it.

## Saving songs

Each time it opens, Prism asks whether to save songs: every one, just this one, or none. To change that later, click the save button at the bottom of the panel, where you can also tick the presets to save, your own included. Songs go to `Music/Prism`, or a folder you choose, as Apple Lossless files in a folder per song.

- **Spotify and Apple Music:** each song is saved under its title once Prism has heard it from start to finish. A song you joined partway or skipped around in isn't saved; Just This One offers to start it over.
- **Other apps:** Prism can't tell which song is playing, so each stretch of sound is saved under the time it started.
- **Audio files:** drop a file on the window, or choose Open Audio File… in the source menu, to play it through Prism, and Save Now to split the whole file at once.

Prism never replaces a file it has already saved.

## Lyrics

Prism plays a few seconds behind, so the lyrics in Music run ahead of what you hear. Click the speech bubble at the top of the panel for lyrics that keep time with Prism, beside it in the window. Click a line to jump to it.

- **Apple Music:** Prism shows Apple's own lyrics, timed to the word, once Music has fetched them. If they don't appear, open the lyrics in Music.
- **Spotify, or when Apple's aren't there:** the lyrics come from [LRCLIB](https://lrclib.net), a public collection. An ⓘ in the corner says so, because the words or their timing may be wrong.

## Screen sharing

When you share your screen with sound, the other side gets the original as well as Prism's mix: macOS lets Prism silence the original at your speakers, but not in what other apps record. With Apple Music, Prism holds Music's own volume almost at zero and makes up for it, so you hear no difference and the original all but disappears from the recording. To leave Music's volume alone, turn off Keep Music's Original Out of Screen Sharing in the ⋯ menu. Turning that off, or quitting Prism, puts Music's volume back.

This doesn't work with other apps yet.

## Good to know

- Prism works with Spotify, Apple Music, YouTube, TIDAL, Deezer, Amazon Music, Safari and Chrome, any other app you pick with Choose App… in the source menu, or every sound your Mac makes with All Mac Audio.
- It needs a one-time 700 MB download to split music. After that it works offline, and nothing you play is uploaded. With the lyrics open, Prism may send LRCLIB a song's title, artist, album and length to look them up. It checks for updates once a day.
- It plays a few seconds behind the original: about 3 seconds (Responsive), 5 (Balanced) or 8 (Studio).
- Closing the window leaves Prism playing from the menu bar. To clear it from the Dock as well, turn on Hide Dock Icon When Window Is Closed in the ⋯ menu; Open Window in the same menu brings both back.
- Prism is in English and Chinese, Simplified and Traditional, and follows the Mac's language. Saved files keep their English names, so Prism finds them again in any language.

## How it works

- Prism taps the chosen app's audio (or the whole Mac's) with a Core Audio process tap, which mutes the original while Prism plays its own mix.
- `Packages/StemSeparation` splits the stream into six stems on the GPU with MLX: BS-Roformer, run a few seconds behind real time by `StreamingSeparator`.
- The mixer applies the preset and each stem's level, mute and solo, and plays the result.
- On first run Prism downloads the public BS-Roformer SW checkpoint (699 MB), checks its SHA-256 and converts it to MLX weights in `~/Library/Application Support/Prism/Models`.

## Build it yourself

You need a Mac with Apple silicon, macOS 26, Xcode 26 with the Metal Toolchain (`xcodebuild -downloadComponent MetalToolchain`) and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
git clone https://github.com/CreatechStudio/prism
cd prism/Prism
xcodegen generate
open Prism.xcodeproj
```

Then run: no Apple Developer account is needed. The first time Prism listens to an app, macOS asks for permission to capture its audio.

To run the tests, press ⌘U. They play no sound and need no model.

`Packages/StemSeparation` is a standalone Swift package. Its tests that need the model read file paths from environment variables; see the top of `StemSeparationTests.swift`.

## Licence

Prism is free software under the GNU General Public License v3.0; see [`LICENSE`](LICENSE). Credits for the code it builds on are in [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).

The original website lives in `docs/` and is served at [prism.mattfalconer.com](https://prism.mattfalconer.com).
