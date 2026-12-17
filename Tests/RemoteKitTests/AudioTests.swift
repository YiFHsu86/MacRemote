import AVFoundation
import AudioToolbox
import Network
import XCTest
@testable import HostCore
@testable import RemoteKit

final class AudioTests: XCTestCase {
    static func sine(frames: Int, channels: AVAudioChannelCount, freq: Double = 440, offset: Int = 0) -> AVAudioPCMBuffer {
        let f = AudioFormats.pcm(channels: channels)
        let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(frames))!
        b.frameLength = AVAudioFrameCount(frames)
        for c in 0 ..< Int(channels) {
            for i in 0 ..< frames { b.floatChannelData![c][i] = Float(0.5 * sin(2 * .pi * freq * Double(i + offset) / 48000)) }
        }
        return b
    }

    func testOpusRoundTripKeepsSignal() throws {
        let enc = try AudioEncoder(channels: 2)
        XCTAssertEqual(enc.codec, .opus)
        var packets: [AudioPacket] = []
        enc.onPacket = { packets.append($0) }
        // 1 秒，按 SCK 常见的不规则块大小喂入。
        var offset = 0, k = 0
        let sizes = [512, 1024, 333]
        while offset < 48000 {
            let size = sizes[k % sizes.count]
            enc.append(Self.sine(frames: size, channels: 2, offset: offset))
            offset += size
            k += 1
        }
        XCTAssertGreaterThan(packets.count, 40)
        let bytes = packets.reduce(0) { $0 + $1.data.count }
        XCTAssertLessThan(Double(bytes * 8) / (Double(offset) / 48000), 160_000, "码率应接近 96 kbps")

        let dec = try AudioDecoder(codec: .opus, sampleRate: 48000, channels: 2)
        var energy: Double = 0, frames = 0
        for p in packets {
            let wire = try AudioPacket.decode(p.encode())
            XCTAssertTrue(dec.matches(wire))
            guard let pcm = dec.decode(wire) else { return XCTFail("解码失败") }
            for i in 0 ..< Int(pcm.frameLength) { energy += Double(pcm.floatChannelData![0][i] * pcm.floatChannelData![0][i]) }
            frames += Int(pcm.frameLength)
        }
        XCTAssertGreaterThan(frames, 40000)
        let rms = sqrt(energy / Double(frames))
        XCTAssertEqual(rms, 0.5 / sqrt(2), accuracy: 0.08, "正弦波经编解码后能量应基本保持")
    }

    func testMonoEncoderAndFormatConversion() throws {
        let enc = try AudioEncoder(channels: 1)
        var count = 0
        enc.onPacket = { _ in count += 1 }
        // 输入 44.1 kHz 立体声，编码器为 48 kHz 单声道，需自动转换。
        let f = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        for _ in 0 ..< 20 {
            let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 4410)!
            b.frameLength = 4410
            enc.append(b)
        }
        XCTAssertGreaterThan(count, 80)
    }

    func testUnknownSealedFrameDoesNotBreakStream() throws {
        let server = try LoopbackTests.TestServer()
        let device = UUID(), psk = randomBytes(32)
        server.keys[device] = psk
        server.onReady = { c in
            c.sendAudio(randomBytes(50))
            c.send(.notice("after audio"))
        }
        let port = try server.start()
        let got = expectation(description: "notice after audio")
        let hs = ClientHandshake(mode: .normal, deviceID: device, keyID: device, deviceName: "t", psk: psk)
        let client = RemoteConnection(endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!), handshake: hs)
        client.onControl = { if $0 == .notice("after audio") { got.fulfill() } }
        client.start()
        wait(for: [got], timeout: 5)
    }
}

final class HostAudioTests: XCTestCase {
    func testSyntheticAudioStream() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macremote-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        var config = HostConfig()
        config.port = UInt16.random(in: 50000 ... 60000)
        config.synthetic = true
        config.downloadsDirectory = dir
        let server = HostServer(config: config, store: FileDeviceStore(directory: dir))
        var link: PairingLink?
        let gotLink = expectation(description: "link")
        server.onSnapshot = { s in if link == nil, s.running, let l = s.pairingLink { link = l; gotLink.fulfill() } }
        server.start()
        wait(for: [gotLink], timeout: 5)
        guard let link else { return }
        let client = RemoteConnection(endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: link.port)!),
                                      handshake: ClientHandshake(mode: .pair, deviceID: UUID(), keyID: link.pairingID, deviceName: "t", psk: link.secret))
        let decoder = try AudioDecoder(codec: .opus, sampleRate: 48000, channels: 2)
        var decodedFrames = 0
        let enough = expectation(description: "0.5 s of audio")
        let stopped = expectation(description: "audio stops after setAudio(false)")
        var disabledAt: Date?
        var afterDisable = 0
        client.onReady = { $0.send(.startStream(StreamRequest(maxLongEdge: 640, fps: 30, audio: true))) }
        client.onVideo = { _ in }
        client.onAudio = { data in
            guard let p = try? AudioPacket.decode(data), let pcm = decoder.decode(p) else { return XCTFail("音频解码失败") }
            if let t = disabledAt, Date().timeIntervalSince(t) > 0.5 { afterDisable += 1 }
            decodedFrames += Int(pcm.frameLength)
            if decodedFrames >= 24000, disabledAt == nil {
                enough.fulfill()
                disabledAt = Date()
                client.send(.setAudio(enabled: false))
                DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { stopped.fulfill() }
            }
        }
        client.start()
        wait(for: [enough, stopped], timeout: 8)
        XCTAssertEqual(afterDisable, 0, "关闭声音后不应再收到音频")
        client.cancel()
        server.stop()
    }
}

final class HostMicTests: XCTestCase {
    func testPhoneMicReachesSink() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macremote-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        var config = HostConfig()
        config.port = UInt16.random(in: 50000 ... 60000)
        config.synthetic = true
        config.downloadsDirectory = dir
        let sink = MemoryMicSink()
        let server = HostServer(config: config, store: FileDeviceStore(directory: dir), micSink: sink)
        var link: PairingLink?
        let gotLink = expectation(description: "link")
        server.onSnapshot = { s in if link == nil, s.running, let l = s.pairingLink { link = l; gotLink.fulfill() } }
        server.start()
        wait(for: [gotLink], timeout: 5)
        guard let link else { return }
        let client = RemoteConnection(endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: link.port)!),
                                      handshake: ClientHandshake(mode: .pair, deviceID: UUID(), keyID: link.pairingID, deviceName: "t", psk: link.secret))
        let ready = expectation(description: "ready")
        let on = expectation(description: "mic on")
        let off = expectation(description: "mic off")
        let info = expectation(description: "hostInfo")
        var micAvailable: Bool?
        client.onReady = { _ in ready.fulfill() }
        client.onControl = { m in
            switch m {
            case .hostInfo(let h) where micAvailable == nil:
                micAvailable = h.micAvailable
                info.fulfill()
            case .micStatus(true, _): on.fulfill()
            case .micStatus(false, _): off.fulfill()
            default: break
            }
        }
        client.start()
        wait(for: [ready], timeout: 5)
        client.send(.micState(active: true))
        wait(for: [on, info], timeout: 3)
        XCTAssertEqual(micAvailable, true)
        XCTAssertTrue(sink.running)

        let enc = try AudioEncoder(channels: 1)
        enc.onPacket = { client.sendAudio($0.encode()) }
        for i in 0 ..< 25 { enc.append(AudioTests.sine(frames: 960, channels: 1, offset: i * 960)) }
        let played = expectation(description: "played")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.8) { played.fulfill() }
        wait(for: [played], timeout: 2)
        XCTAssertGreaterThan(sink.frames, 20000, "Mac 端应收到约 0.5 秒的麦克风声音")

        client.send(.micState(active: false))
        wait(for: [off], timeout: 3)
        XCTAssertFalse(sink.running)
        client.cancel()
        server.stop()
    }
}

/// 只在本机装了 MacRemote 麦克风驱动时运行。
final class VirtualMicDeviceTests: XCTestCase {
    func testVirtualMicSinkLoopsBackAndRestoresDefaultInput() throws {
        guard let device = AudioDevices.device(uid: AudioDevices.micUID) else { throw XCTSkip("未安装 MacRemote 麦克风驱动") }
        let before = AudioDevices.defaultInput
        let sink = VirtualMicSink()
        sink.switchDefaultInput = ProcessInfo.processInfo.environment["MR_NOSWITCH"] == nil
        try sink.start()
        if sink.switchDefaultInput { XCTAssertEqual(AudioDevices.defaultInput, device, "使用期间应设为默认输入") }

        // 另起录音：AudioQueue 按 UID 绑定虚拟设备的输入端（真实场景是别的 App 在读）。
        final class Box { var samples: [Float] = []; let lock = NSLock() }
        let box = Box()
        var fmt = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                              mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        var rq: AudioQueueRef?
        XCTAssertEqual(AudioQueueNewInput(&fmt, { ud, q, buf, _, _, _ in
            let box = Unmanaged<Box>.fromOpaque(ud!).takeUnretainedValue()
            let n = Int(buf.pointee.mAudioDataByteSize) / 4
            box.lock.withLock { box.samples.append(contentsOf: UnsafeBufferPointer(start: buf.pointee.mAudioData.assumingMemoryBound(to: Float.self), count: n)) }
            AudioQueueEnqueueBuffer(q, buf, 0, nil)
        }, Unmanaged.passUnretained(box).toOpaque(), nil, nil, 0, &rq), noErr)
        var uid = AudioDevices.micUID as CFString
        XCTAssertEqual(AudioQueueSetProperty(rq!, kAudioQueueProperty_CurrentDevice, &uid, UInt32(MemoryLayout<CFString>.size)), noErr)
        for _ in 0 ..< 4 { var b: AudioQueueBufferRef?; AudioQueueAllocateBuffer(rq!, 4096, &b); AudioQueueEnqueueBuffer(rq!, b!, 0, nil) }
        XCTAssertEqual(AudioQueueStart(rq!, nil), noErr)
        _ = device
        // 模拟手机持续发声：每 20 ms 一包，共 1.5 秒。
        for i in 0 ..< 75 {
            sink.play(AudioTests.sine(frames: 960, channels: 1, freq: 1000, offset: i * 960))
            Thread.sleep(forTimeInterval: 0.02)
        }
        AudioQueueStop(rq!, true)
        AudioQueueDispose(rq!, true)
        sink.stop()
        if let before { XCTAssertEqual(AudioDevices.defaultInput, before, "结束后应恢复原默认输入") }

        let tail = box.lock.withLock { Array(box.samples.suffix(24000)) }
        let rms = sqrt(tail.reduce(0) { $0 + Double($1 * $1) } / Double(max(tail.count, 1)))
        XCTAssertGreaterThan(rms, 0.25, "应录到持续的正弦波（rms=\(rms)）")
    }
}
