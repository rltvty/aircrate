import SwiftUI

@main
struct AirCrate: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var app

    var body: some Scene {
        @Bindable var player = app.player
        return Window("AirCrate", id: "player") {
            PlayerView(library: app.library, player: player, mini: false)
                .background(WindowReader(player: player))
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .toolbar) {
                Button(player.drawerOpen ? "Hide Playlist" : "Show Playlist") {
                    player.toggleDrawer()
                }
                Toggle("Always on Top", isOn: $player.pinned)
                Button(player.menuOnly ? "Show Player" : "Hide Player") { player.toggleMenuOnly() }
            }
        }
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate {
    let library = Library(radio: Radio())
    lazy var player = PlayerWindow(defaults: library.radio.history.defaults)
    private lazy var status = StatusItem(library: library, player: player)

    func applicationDidFinishLaunching(_ notification: Notification) {
        status.install()
        player.restoreVisibility()
        Task { await library.loadStations() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let alert = NSAlert()
        alert.messageText = "Quit AirCrate?"
        alert.informativeText = library.radio.captureEnabled
            ? "Playback and recording will stop. Any unfinished recording will be discarded."
            : "Playback will stop."
        alert.addButton(withTitle: "Keep Running")
        alert.addButton(withTitle: "Quit AirCrate").hasDestructiveAction = true
        alert.window.level = .modalPanel
        sender.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        library.stop()
        library.radio.shutdown()
    }
}

private let phosphor = Color(red: 0.39, green: 1, blue: 0.22)
private let gold = Color(red: 1, green: 0.8, blue: 0.3)
private let panel = Color(red: 0.16, green: 0.16, blue: 0.24)

private extension Interest {
    var label: String {
        switch self {
        case .voice: "Lyrics / voice"
        case .bassline: "Bassline"
        case .drums: "Drumbeat"
        case .melody: "Melody"
        case .other: "Other"
        }
    }

    var symbol: String {
        switch self {
        case .voice: "mic.fill"
        case .bassline: "guitars"
        case .drums: "metronome.fill"
        case .melody: "music.note"
        case .other: "ellipsis.circle"
        }
    }
}

private struct Key: ButtonStyle {
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.fixedSize()
            .font(.system(size: 12, weight: .bold, design: .monospaced))
            .foregroundStyle(panel)
            .padding(.horizontal, 12).frame(height: 30)
            .background(LinearGradient(colors: [.white, Color(red: 0.56, green: 0.63, blue: 0.73)],
                                       startPoint: .top, endPoint: .bottom))
            .border(.white.opacity(0.65))
            .shadow(color: .black, radius: 0, x: 1, y: 2)
            .brightness(configuration.isPressed ? -0.22 : 0)
            .opacity(enabled ? 1 : 0.45)
    }
}

struct PlayerView: View {
    @Environment(\.openWindow) private var openWindow
    @Bindable var library: Library
    let player: PlayerWindow
    let mini: Bool
    private var radio: Radio { library.radio }
    private var playing: Bool { library.playing }
    private var paused: Bool { library.paused }
    private var history: History { radio.history }
    private var track: String { library.title }
    private var stationName: String { radio.station?.name ?? "No station" }
    @State private var trashSelection: [SavedTrack] = []
    @State private var confirmEmptyTrash = false
    @State private var trashError: String?
    @State private var confirmStopRecording = false
    private var showRemaining: Bool { library.showRemaining }
    @GestureState private var scrubFraction: Double?

    var body: some View {
        if mini {
            miniPlayer.focusEffectDisabled()
        } else {
            mainPlayer.focusEffectDisabled()
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    library.refresh()
                }
                .onChange(of: player.drawerOpen) {
                    if player.drawerOpen && player.selectedTab != .stations { library.refresh() }
                }
                .alert("Empty AirCrate Trash?", isPresented: $confirmEmptyTrash) {
                    Button("Cancel", role: .cancel) {}
                    Button("Move to macOS Trash", role: .destructive) {
                        do { try library.emptyTrash(trashSelection) }
                        catch { trashError = error.localizedDescription }
                    }
                } message: {
                    Text("Move \(trashSelection.count) \(trashSelection.count == 1 ? "recording" : "recordings") to macOS Trash? AirCrate will skip recording future repeats.")
                }
                .alert("Couldn’t empty Trash", isPresented: Binding(
                    get: { trashError != nil }, set: { if !$0 { trashError = nil } }
                )) {
                    Button("OK") { trashError = nil }
                } message: { Text(trashError ?? "") }
                .alert("Stop recording?", isPresented: $confirmStopRecording) {
                    Button("Keep Recording", role: .cancel) {}
                    Button("Stop Recording", role: .destructive) { radio.stop() }
                } message: {
                    Text("Any unfinished recording will be discarded. Playback and saved files will be unaffected.")
                }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
                    guard let window = event.object as? NSWindow, window === player.window else { return }
                    // If the user cancels termination, restore the window they just closed.
                    DispatchQueue.main.async { [openWindow] in
                        NSApp.terminate(nil)
                        openWindow(id: "player")
                    }
                }
        }
    }

    private var miniPlayer: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(stationName).bold()
                Spacer()
                Circle().fill(captureColor).frame(width: 8, height: 8)
                Text(radio.captureStatus.rawValue).foregroundStyle(captureColor)
            }.font(.caption)
            Text(track.isEmpty ? "Waiting for track…" : track)
                .font(.system(size: 14, weight: .semibold)).lineLimit(2)
                .foregroundStyle(.white).help(track)
            if radio.controls(for: track) != .none {
                HStack { trackControls(track, showLabel: true) }
            }
            transport.buttonStyle(Key()).disabled(radio.station == nil)
        }
        .padding(14).frame(width: 362)
        .foregroundStyle(phosphor).background(panel.gradient)
    }

    var mainPlayer: some View {
        VStack(spacing: 10) {
            heading("AIRCRATE   /   RADIO").padding(.horizontal, 62).frame(height: 28)
                .overlay(alignment: .trailing) { windowControls }
            display
            if library.current != nil {
                progress
            } else {
                HStack {
                    Text(stationName)
                    Spacer()
                    Text("BUFFER  " + clock(library.monitor.buffered)).foregroundStyle(gold)
                }.frame(height: 20)
            }
            transport.disabled(radio.station == nil)
            if let message = history.tagError ?? library.error ?? library.monitor.error ?? radio.error ?? library.catalogError {
                Text(message).foregroundStyle(gold).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
            if player.drawerOpen {
                HStack {
                    stripe
                    tab(.stations)
                    tab(.recent)
                    tab(.trash)
                    stripe
                }
                Group {
                    switch player.selectedTab {
                    case .stations: stationList
                    case .recent: recentList
                    case .trash: trashList
                    }
                }
                .focusable(false)
                .frame(height: 175).background(.black).border(.gray)
                HStack {
                    Text(radio.captureStatus.rawValue.uppercased()).bold().foregroundStyle(captureColor)
                    Text(radio.title ?? stationName)
                        .foregroundStyle(.white.opacity(0.8))
                    Spacer(minLength: 0)
                }
                .font(.system(size: 11, design: .monospaced))
                .help(recordingInfo)
            }
        }
        .lineLimit(1).font(.system(size: 13, weight: .medium, design: .monospaced))
        .buttonStyle(Key()).foregroundStyle(phosphor)
        .padding(.horizontal, 14).padding(.bottom, player.drawerOpen ? 14 : 8).frame(width: 430)
        .padding(.top, -28).background(panel.gradient)
    }

    private func heading(_ title: String) -> some View {
        HStack {
            stripe
            Text(title).bold().tracking(1).fixedSize().foregroundStyle(.white)
            stripe
        }
    }

    private var stripe: some View {
        VStack(spacing: 2) {
            ForEach(0..<3, id: \.self) { _ in Rectangle().fill(gold).frame(height: 1) }
        }
    }

    private var meters: some View {
        TimelineView(.periodic(from: .now, by: playing && !paused ? 0.08 : 1)) { _ in
            let position = scrubFraction.map { $0 * library.duration } ?? library.position
            let time = library.current != nil && showRemaining ? "−" + clock((library.duration - position).rounded(.up)) : clock(position)
            let levels = library.levels()
            VStack(spacing: 4) {
                Button { library.showRemaining.toggle() } label: {
                    Text(time)
                        .font(.system(size: 32, weight: .medium, design: .monospaced))
                        .minimumScaleFactor(0.6)
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).focusable(false)
                .disabled(library.current == nil)
                .help(showRemaining ? "Show elapsed time" : "Show remaining time")
                .accessibilityLabel(showRemaining ? "Time remaining" : "Elapsed time")
                .accessibilityValue(time)
                ForEach(0..<2, id: \.self) { channel in
                    let peak = levels.indices.contains(channel) ? levels[channel] : 0
                    HStack(spacing: 2) {
                        ForEach(0..<16, id: \.self) { i in
                            Rectangle().fill(i < 12 ? phosphor : gold)
                                .opacity(Float(i) < sqrt(max(peak, 0)) * 16 ? 1 : 0.17)
                        }
                    }.frame(height: 5)
                }
            }
        }.frame(width: 116).fixedSize(horizontal: true, vertical: false)
    }

    private var display: some View {
        HStack(spacing: 12) {
            meters
            VStack(alignment: .leading, spacing: 6) {
                Text(track.isEmpty ? (library.enabled ? (playing ? "Waiting for ICY title" : "Connecting…") : "Playback stopped") : track)
                    .lineLimit(2, reservesSpace: true)
                    .help(library.current?.url.lastPathComponent ?? track)
                HStack {
                    Text(paused ? "Ⅱ PAUSED" : playing ? "▶ PLAYING" : library.enabled ? "WAITING" : "STOPPED")
                    Spacer()
                    if playing, let rate = library.sampleRate {
                        if library.current == nil, let bitrate = library.monitor.bitrate {
                            Text("MP3  \(bitrate) kbps")
                        } else {
                            Text("MP3  " + (Double(rate) / 1000).formatted() + " kHz")
                        }
                    }
                }.foregroundStyle(gold)
                HStack {
                    trackControls(track, showLabel: true)
                }.frame(height: 20)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12).background(.black).border(.gray)
        .contextMenu { revealItem(track) }
    }

    private func clock(_ interval: TimeInterval) -> String {
        let seconds = Int(max(0, interval))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    private var progress: some View {
        TimelineView(.periodic(from: .now, by: playing && !paused ? 0.1 : 1)) { _ in
            let duration = library.duration
            let fraction = scrubFraction ?? (duration > 0 ? min(1, max(0, library.position / duration)) : 0)
            HStack(spacing: 9) {
                GeometryReader { proxy in
                    let travel = max(1, proxy.size.width - 16)
                    let x = travel * fraction
                    ZStack(alignment: .leading) {
                        Rectangle().fill(.black).frame(height: 8).border(.gray)
                        Rectangle().fill(gold).frame(width: x + 8, height: 4)
                        Rectangle().fill(gold.gradient).frame(width: 16, height: 14)
                            .border(.white.opacity(0.7))
                            .overlay(Text("Ⅲ").font(.system(size: 9, weight: .bold)).foregroundStyle(panel))
                            .offset(x: x)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .updating($scrubFraction) { drag, value, _ in
                            value = min(1, max(0, (drag.location.x - 8) / travel))
                        }
                        .onEnded { drag in
                            library.seek(to: duration * ((drag.location.x - 8) / travel))
                        })
                }
                .id(library.current?.url)
                .frame(height: 20)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Track position")
                .accessibilityValue(clock(fraction * duration) + " of " + clock(duration))
                .accessibilityAdjustableAction { direction in
                    library.seek(to: library.position + (direction == .increment ? 5 : -5))
                }
                .help("Click or drag to seek")
                Text(clock(duration.rounded(.up))).foregroundStyle(gold)
            }
            .disabled(duration <= 0).opacity(duration > 0 ? 1 : 0.4)
        }
    }

    private var sourceLabel: String {
        switch library.mode {
        case .preview: "Recent recording"
        case .delayed: "Delayed stream"
        default: "Station stream"
        }
    }

    private var liveColor: Color {
        switch library.mode {
        case .live: phosphor
        case .delayed: gold
        case .preview: .cyan
        case .connecting, .stopped: .gray
        }
    }

    private var transport: some View {
        HStack(spacing: 6) {
            Button {
                library.togglePause()
            } label: {
                Image(systemName: playing && !paused ? "pause.fill" : "play.fill")
            }
            .focusable(false)
            .disabled(library.enabled && !playing)
            .help(paused ? "Resume" : playing ? "Pause" : "Play")
            Button { library.live() } label: {
                HStack(spacing: 6) {
                    Circle().fill(liveColor).frame(width: 8, height: 8)
                        .shadow(color: liveColor, radius: 4)
                    Text("LIVE").bold().foregroundStyle(liveColor)
                }
                .frame(width: 65, height: 30)
                .background(.black)
                .border(liveColor.opacity(0.7))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).focusable(false)
            .help("Jump to live and discard buffered audio")
            .accessibilityValue(sourceLabel)
            if !mini {
                recordingButton
                if let item = library.tracks.first(where: { $0.title == track }) {
                    Button { NSWorkspace.shared.activateFileViewerSelecting([item.url]) } label: {
                        Image(systemName: "folder").frame(width: 24, height: 30).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).focusable(false)
                    .help("Reveal in Finder • " + item.title)
                    .accessibilityLabel("Reveal in Finder")
                }
            }
            if library.canResumeStream {
                Button("RESUME") { library.resumeStream() }
                    .focusable(false)
                    .accessibilityLabel("Resume stream")
                    .help("Resume the stream where you left off")
            }
            Spacer(minLength: 0)
            Button { library.muted.toggle() } label: {
                Image(systemName: library.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 16)).frame(width: 30, height: 30)
                    .foregroundStyle(library.muted ? gold : .white)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain).focusable(false)
            .accessibilityLabel(library.muted ? "Unmute" : "Mute")
            .help(library.muted ? "Unmute" : "Mute")
            Slider(value: $library.volume, in: 0...1).tint(gold).frame(width: 80)
                .focusable(false)
                .accessibilityLabel("Volume")
        }
    }

    private func tab(_ tab: PlayerWindow.Tab) -> some View {
        Button(tab.rawValue) {
            player.selectedTab = tab
            if tab != .stations { library.refresh() }
        }
            .buttonStyle(.plain).focusable(false).bold().tracking(1).fixedSize()
            .foregroundStyle(player.selectedTab == tab ? gold : .white)
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(player.selectedTab == tab ? Color.black : Color.clear)
    }

    @ViewBuilder
    private func trackControls(_ title: String, showLabel: Bool = false) -> some View {
        let controls = radio.controls(for: title)
        let marked = history.marks(for: title).trashed
        if controls != .none && !marked { interests(title) }
        if showLabel { Spacer(minLength: 0) }
        if controls == .saved && !marked { flag(title, showLabel: showLabel) }
        if controls != .none {
            Button { history.toggleTrash(title) } label: {
                HStack(spacing: 4) {
                    if marked { Text("RESTORE").font(.caption.bold()) }
                    Image(systemName: marked ? "arrow.uturn.backward" : "trash")
                        .frame(width: 20, height: 20)
                }.contentShape(Rectangle()).foregroundStyle(marked ? gold : Color.gray)
            }
            .buttonStyle(.plain).focusable(false)
            .help(marked ? "Restore from AirCrate Trash" : "Mark for Trash. Keep the file until Empty Trash.")
            .accessibilityLabel((marked ? "Restore " : "Mark for Trash ") + title)
        }
    }

    private func flag(_ title: String, showLabel: Bool) -> some View {
        let flagged = history.request(for: title) != nil
        let help = flagged ? "Cancel re-recording" : "Flag bad recording and record the next full play"
        return Button {
            history.toggleFlag(title)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: flagged ? "flag.fill" : "flag")
                if showLabel { Text(flagged ? "FLAGGED" : "FLAG BAD").font(.caption.bold()) }
            }
            .foregroundStyle(flagged ? Color.orange : Color(white: 0.74))
            .frame(minWidth: 22, minHeight: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain).focusable(false)
        .help(help)
        .accessibilityLabel(help + " • " + title)
    }

    private func interests(_ title: String) -> some View {
        let selected = history.marks(for: title).interests
        return HStack(spacing: 1) {
            ForEach(Interest.allCases, id: \.self) { interest in
                let active = selected.contains(interest)
                Button { history.toggleInterest(title, interest) } label: {
                    Image(systemName: interest.symbol)
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 22, height: 20).contentShape(Rectangle())
                        .foregroundStyle(active ? panel : Color(white: 0.72))
                        .background(active ? gold : Color.clear, in: RoundedRectangle(cornerRadius: 3))
                }
                .buttonStyle(.plain).focusable(false)
                .help(interest.label)
                .accessibilityLabel(interest.label + " • " + title)
                .accessibilityValue(active ? "Selected" : "Off")
            }
        }
    }

    private var trashList: some View {
        let tracks = library.trashTracks
        return VStack(spacing: 0) {
            if tracks.isEmpty {
                Spacer()
                Text("No saved tracks marked for Trash.")
                Text("Marking a track keeps it until you empty Trash.")
                    .foregroundStyle(.gray).font(.caption)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(tracks) { item in
                            HStack {
                                Button { library.play(item) } label: {
                                    Text("▶ " + item.title).lineLimit(2)
                                }.help("Preview • " + item.title)
                                Spacer()
                                Button("RESTORE") { history.toggleTrash(item.title) }
                                    .foregroundStyle(gold)
                            }
                            .buttonStyle(.plain).padding(.horizontal, 9).frame(height: 42)
                            .contextMenu { revealItem(item.title) }
                        }
                    }
                }
                HStack {
                    Text("\(tracks.count) marked").foregroundStyle(.white)
                    Spacer()
                    Button("EMPTY TRASH…") {
                        trashSelection = tracks
                        confirmEmptyTrash = true
                    }.buttonStyle(.plain).foregroundStyle(.orange).bold()
                }.padding(9).background(panel)
            }
        }.frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func revealItem(_ title: String) -> some View {
        if let item = library.tracks.first(where: { $0.title == title }) {
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
        }
    }

    private var recentList: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if history.recent.isEmpty {
                    Text("Play a station to see recent tracks.").padding(.top, 70)
                }
                ForEach(history.recent, id: \.self) { title in
                    HStack {
                        if let item = library.tracks.first(where: { $0.title == title }) {
                            Button { library.play(item) } label: {
                                Text("▶ " + title).lineLimit(2)
                            }.buttonStyle(.plain).focusable(false).help("Play saved file • " + title)
                        } else {
                            Text(title).lineLimit(2).help(title)
                        }
                        Spacer(minLength: 4)
                        trackControls(title)
                    }
                    .padding(.horizontal, 9).frame(height: 42)
                    .foregroundStyle(title == track ? .white : phosphor)
                    .background(title == track ? Color.indigo.opacity(0.65) : .black)
                    .contextMenu { revealItem(title) }
                }
            }
        }
    }

    private var stationList: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(library.stations.enumerated()), id: \.element.id) { index, station in
                    let selected = station.id == radio.station?.id
                    Button {
                        radio.select(station)
                        library.live()
                    } label: {
                        HStack {
                            Text(String(format: "%02d", index + 1)).opacity(0.65)
                            Text(station.name)
                            Spacer()
                            if selected { Text(radio.captureEnabled ? "▶" : "◆") }
                        }
                        .padding(.horizontal, 9).frame(height: 25)
                        .foregroundStyle(selected ? .white : phosphor)
                        .background(selected ? Color.indigo.opacity(0.65) : .black)
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain).focusable(false)
                }
            }
        }
    }

    private var captureColor: Color {
        switch radio.captureStatus {
        case .recording: .red
        case .saved: phosphor
        case .disabled: .gray
        default: gold
        }
    }

    private var recordingInfo: String {
        radio.captureStatus.rawValue + " • " + (radio.title ?? stationName)
    }

    private var recordingButton: some View {
        Button {
            if radio.captureEnabled { confirmStopRecording = true } else { radio.start() }
        } label: {
            Image(systemName: radio.captureEnabled ? "record.circle.fill" : "record.circle")
                .font(.system(size: 19)).foregroundStyle(captureColor)
                .frame(width: 30, height: 30).contentShape(Rectangle())
        }
        .buttonStyle(.plain).focusable(false)
        .accessibilityLabel(radio.captureEnabled ? "Stop recording" : "Start recording")
        .accessibilityValue(recordingInfo)
        .help(recordingInfo + (radio.captureEnabled ? "\nStop recording…" : "\nStart recording"))
    }

    private var windowControls: some View {
        HStack(spacing: 2) {
            Button { player.pinned.toggle() } label: {
                Image(systemName: player.pinned ? "pin.fill" : "pin")
                    .foregroundStyle(player.pinned ? gold : .white)
                    .frame(width: 26, height: 26).contentShape(Rectangle())
            }
            .focusable(false)
            .help(player.pinned ? "Disable Always on Top" : "Keep player on top")
            .accessibilityLabel("Always on Top")
            .accessibilityValue(player.pinned ? "On" : "Off")
            Button { player.toggleDrawer() } label: {
                Image(systemName: player.drawerOpen ? "chevron.up" : "chevron.down")
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26).contentShape(Rectangle())
            }
            .focusable(false)
            .help(player.drawerOpen ? "Hide stations and recent tracks" : "Show stations and recent tracks")
            .accessibilityLabel(player.drawerOpen ? "Hide playlist" : "Show playlist")
        }
        .buttonStyle(.plain)
    }
}
