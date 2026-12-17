import AVFoundation
import CoreAudio

/// Default-device changes can leave the sample rate unchanged, so the engine
/// configuration notification alone doesn't cover every output switch.
final class DefaultOutputObserver {
    private var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    private let system = AudioObjectID(kAudioObjectSystemObject)
    private let listener: AudioObjectPropertyListenerBlock

    init(changed: @escaping @MainActor @Sendable () -> Void) {
        listener = { _, _ in
            Task { @MainActor in changed() }
        }
        AudioObjectAddPropertyListenerBlock(system, &address, .main, listener)
    }

    deinit {
        AudioObjectRemovePropertyListenerBlock(system, &address, .main, listener)
    }
}

/// One output graph per device configuration. The stream decoder and its
/// pending PCM live outside the graph so they survive a device switch.
@MainActor
final class AudioOutput: NSObject {
    let engine = AVAudioEngine()
    let node = AVAudioPlayerNode()
    private let changed: @MainActor @Sendable () -> Void

    init(format: AVAudioFormat, volume: Float, changed: @escaping @MainActor @Sendable () -> Void) throws {
        self.changed = changed
        super.init()
        let hardware = engine.outputNode.outputFormat(forBus: 0)
        guard hardware.channelCount > 0, hardware.sampleRate > 0 else {
            throw RadioError("Waiting for audio output.")
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        node.volume = volume
        try engine.start()
        NotificationCenter.default.addObserver(self, selector: #selector(configurationChanged),
                                               name: .AVAudioEngineConfigurationChange, object: engine)
    }

    // Never tear down the engine on its own notification queue.
    @objc private nonisolated func configurationChanged(_ note: Notification) {
        Task { @MainActor [weak self] in self?.changed() }
    }

    func stop() {
        NotificationCenter.default.removeObserver(self)
        node.stop()
        engine.stop()
    }
}
