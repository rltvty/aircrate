# AirCrate

A macOS player for HTTPS MP3 radio streams. Pause live audio, preview recent
tracks, and tag vocals, basslines, drums, melodies and other interests in each MP3.

One, two or three or more interests give a track 3, 4 or 5 stars respectively.
Clearing all interests removes the rating. Existing ratings stay until you edit interests.

Review or restore marked tracks in the Trash tab. Confirming Empty Trash moves
the MP3s to macOS Trash and leaves markers in `~/Music/AirCrate/Skipped/`
to prevent repeat recordings.

## Setup

Create `~/Music/AirCrate/config.json` with your own stream URL.

```json
{
  "stations": [
    { "id": "radio", "name": "My Radio", "url": "https://example.org/live.mp3" }
  ]
}
```

You can also set `catalogURL` to an HTTPS channel catalog matching the
[station schema](Sources/AirCrate/Station.swift). Restart after editing.

Build with Swift 6 on macOS 14 or later.

```sh
./bundle-app
open .build/AirCrate.app
```

Click the menu-bar waveform for the mini player. Right-click it to show or
hide the main player, mute audio, or quit. AirCrate remembers player visibility.

Recording requires ICY track titles. AirCrate saves complete tracks to
`~/Music/AirCrate/`. Run `./swift-local test` for offline tests.
