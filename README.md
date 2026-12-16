# AirCrate

A macOS player for HTTPS MP3 radio streams. Pause live audio, preview recent
tracks, and save star ratings in the MP3 files.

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
