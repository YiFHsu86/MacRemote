#if os(iOS)
import AVFoundation
import RemoteKit

/// 播放 Mac 的声音：网络队列上解码后排入播放节点；排队超过 200 ms 就丢包，保证不越拖越晚。
final class AudioPlayer: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private var decoder: AudioDecoder?
    private let lock = NSLock()
    private var queuedFrames = 0
    private var running = false
    private static let maxQueuedSeconds = 0.2

    init() {
        engine.attach(node)
    }

    func receive(_ data: Data) {
        guard let packet = try? AudioPacket.decode(data) else { return }
        if decoder.map({ !$0.matches(packet) }) ?? true {
            guard let d = try? AudioDecoder(codec: packet.codec, sampleRate: Double(packet.sampleRate), channels: AVAudioChannelCount(packet.channels)) else { return }
            decoder = d
            restart(format: d.outputFormat)
        }
        guard running, let pcm = decoder?.decode(packet) else { return }
        let limit = Int(Self.maxQueuedSeconds * pcm.format.sampleRate)
        let frames = Int(pcm.frameLength)
        guard lock.withLock({ queuedFrames + frames <= limit }) else { return }
        lock.withLock { queuedFrames += frames }
        node.scheduleBuffer(pcm, completionCallbackType: .dataConsumed) { [weak self] _ in
            self?.lock.withLock { self?.queuedFrames -= frames }
        }
    }

    private func restart(format: AVAudioFormat) {
        stop()
        do {
            try AudioSessionCoordinator.shared.setPlayback(true)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            try engine.start()
            node.play()
            running = true
        } catch {
            running = false
        }
    }

    func stop() {
        guard running else { return }
        node.stop()
        engine.stop()
        running = false
        lock.withLock { queuedFrames = 0 }
        try? AudioSessionCoordinator.shared.setPlayback(false)
    }
}

/// 播放与录音共用一个 AVAudioSession：开麦时切到 playAndRecord（语音模式，带回声消除），否则只播放。
final class AudioSessionCoordinator: @unchecked Sendable {
    static let shared = AudioSessionCoordinator()
    private let lock = NSLock()
    private var playback = false
    private var recording = false

    func setPlayback(_ on: Bool) throws { try update { playback = on } }
    func setRecording(_ on: Bool) throws { try update { recording = on } }

    private func update(_ change: () -> Void) throws {
        try lock.withLock {
            change()
            let session = AVAudioSession.sharedInstance()
            if recording {
                try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers])
            } else {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            }
            try session.setPreferredIOBufferDuration(0.01)
            if playback || recording { try session.setActive(true) } else { try session.setActive(false, options: .notifyOthersOnDeactivation) }
        }
    }
}

/// 把 iPhone 麦克风编码成 Opus 单声道发给 Mac。
final class MicStreamer: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private var encoder: AudioEncoder?
    private(set) var running = false

    func start(send: @escaping (Data) -> Void) throws {
        guard !running else { return }
        try AudioSessionCoordinator.shared.setRecording(true)
        let input = engine.inputNode
        try? input.setVoiceProcessingEnabled(true)
        let format = input.outputFormat(forBus: 0)
        let encoder = try AudioEncoder(channels: 1)
        encoder.onPacket = { send($0.encode()) }
        self.encoder = encoder
        input.installTap(onBus: 0, bufferSize: 960, format: format) { buffer, _ in encoder.append(buffer) }
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            try? AudioSessionCoordinator.shared.setRecording(false)
            throw error
        }
        running = true
    }

    func stop() {
        guard running else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        encoder = nil
        running = false
        try? AudioSessionCoordinator.shared.setRecording(false)
    }
}
#endif
