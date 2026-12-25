# AirCrate

AirCrate is a macOS 14+ radio player and MP3 recorder built with Swift 6,
SwiftUI and AVFoundation. See [README.md](README.md) for user-facing behavior.

## Development

Run commands from the repository root. The Swift wrapper handles a Command
Line Tools compatibility issue on some Macs.

- `./swift-local build` compiles the app without launching it.
- `./swift-local test` runs the offline suite. Use temporary folders and
  isolated UserDefaults suites in tests to protect the user's music and settings.
- `AIRCRATE_LIVE=1 ./swift-local test` also exercises the live radio service.
- `./bundle-app` builds and signs `.build/AirCrate.app`, including the Dock
  icon from `Resources/AirCrate.png`. Restarting discards the unfinished take.

## Code map

The app lives in `Sources/AirCrate/`. Tests live in `Tests/AirCrateTests/`.

- `AirCrate.swift`, `PlayerWindow.swift` and `StatusItem.swift` manage the
  main window, drawer and menu-bar player. Both views share one Library and Radio.
- `Station.swift` loads the station catalog. `Radio.swift` feeds the monitor
  and recorder from one connection. `ICY.swift` separates metadata from
  audio before `MP3.swift` parses the frames.
- `Monitor.swift` buffers stream playback. `Library.swift` handles saved
  previews and returning to the buffered stream.
- `TrackWriter.swift` chooses boundaries. `History.swift` tracks recent
  titles and ratings. `ID3.swift` reads and writes MP3 tags.

## Behavior to preserve

- Pausing freezes the displayed track and time while capture continues.
  RESUME returns to the buffered position. LIVE discards the buffer.
- Use ICY title changes for cuts. Skip the initial partial song, retaining
  enough audio for pre-roll. Keep three seconds of overlap on each end
  and preserve whole MP3 frames without re-encoding.
- Keep incomplete takes in memory. Publish complete tracks only under
  `~/Music/AirCrate/`. Reuse existing files unless flagged for a retake.
  Archive the original in `Flagged/` only once the replacement is complete.
- Persist interests, ratings, Trash and retake flags in the MP3 tags. Keep the ten most
  recent distinct titles in memory for the current session.
