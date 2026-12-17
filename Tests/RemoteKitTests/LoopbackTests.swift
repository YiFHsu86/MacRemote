import CoreVideo
import Network
import VideoToolbox
import XCTest
@testable import RemoteKit

/// M0：真实 TCP（本机回环）+ 加密握手 + HEVC 硬编 → 组包 → 硬解。
final class LoopbackTests: XCTestCase {
    final class TestServer {
        let listener: NWListener
        let macID = UUID()
        var keys: [UUID: Data] = [:]
        var connections: [RemoteConnection] = []
        var onReady: ((RemoteConnection) -> Void)?
        let queue = DispatchQueue(label: "test.server")

        init() throws {
            listener = try NWListener(using: ConnectionParameters.tcp(), on: .any)
        }

        func start() throws -> UInt16 {
            let ready = DispatchSemaphore(value: 0)
            listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
            listener.newConnectionHandler = { [unowned self] nw in
                let c = RemoteConnection(connection: nw, role: .server(macID: macID) { [unowned self] hello in
                    keys[hello.keyID].map { .success($0) } ?? .failure(.rejected(RejectReason.unknownDevice))
                })
                c.onReady = { [unowned self] in onReady?($0) }
                connections.append(c)
                c.start()
            }
            listener.start(queue: queue)
            XCTAssertEqual(ready.wait(timeout: .now() + 5), .success)
            return listener.port!.rawValue
        }
    }

    func connectClient(port: UInt16, deviceID: UUID, psk: Data) -> RemoteConnection {
        let hs = ClientHandshake(mode: .normal, deviceID: deviceID, keyID: deviceID, deviceName: "test", psk: psk)
        return RemoteConnection(endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!), handshake: hs)
    }

    func testEncryptedControlRoundTripAndRejection() throws {
        let server = try TestServer()
        let device = UUID(), psk = randomBytes(32)
        server.keys[device] = psk
        server.onReady = { c in
            c.onControl = { m in if case .ping(let t) = m { c.send(.pong(t)) } }
        }
        let port = try server.start()

        let client = connectClient(port: port, deviceID: device, psk: psk)
        let pong = expectation(description: "pong")
        client.onReady = { c in
            XCTAssertEqual(c.peerMacID, server.macID)
            c.send(.ping(42))
        }
        client.onControl = { m in if m == .pong(42) { pong.fulfill() } }
        client.start()
        wait(for: [pong], timeout: 5)
        client.cancel()

        let stranger = connectClient(port: port, deviceID: UUID(), psk: randomBytes(32))
        let rejected = expectation(description: "rejected")
        stranger.onClose = { reason in
            XCTAssertEqual(reason, .rejected(RejectReason.unknownDevice))
            rejected.fulfill()
        }
        stranger.start()
        wait(for: [rejected], timeout: 5)

        let wrongKey = connectClient(port: port, deviceID: device, psk: randomBytes(32))
        let failed = expectation(description: "wrong key")
        wrongKey.onReady = { _ in XCTFail("错误密钥不应握手成功") }
        wrongKey.onClose = { _ in failed.fulfill() }
        wrongKey.start()
        wait(for: [failed], timeout: 5)
    }

    func testVideoPipelineOverLoopback() throws {
        let width = 1920, height = 1080, frames = 90
        let server = try TestServer()
        let device = UUID(), psk = randomBytes(32)
        server.keys[device] = psk

        let encoder = try VideoEncoder(width: width, height: height, fps: 60, bitrateKbps: 12000)
        var serverConn: RemoteConnection?
        var seq: UInt32 = 0
        var encodeMs: [Double] = []
        let sendQueue = DispatchQueue(label: "send")
        encoder.onFrame = { frame in
            sendQueue.async {
                seq += 1
                encodeMs.append(Double(frame.encodeNanos) / 1e6)
                serverConn?.sendVideo(frame.packet(seq: seq).encode())
            }
        }
        let connected = expectation(description: "server ready")
        server.onReady = { c in serverConn = c; connected.fulfill() }
        let port = try server.start()

        let decoder = try TestDecoder()
        let builder = SampleBufferBuilder()
        var latencies: [Double] = []
        var decoded = 0
        var keyframes = 0
        let done = expectation(description: "all frames decoded")
        let client = connectClient(port: port, deviceID: device, psk: psk)
        client.onVideo = { data in
            do {
                let packet = try VideoPacket.decode(data)
                if packet.isKeyframe { keyframes += 1 }
                let sample = try builder.makeSampleBuffer(packet)
                try decoder.decode(sample)
                latencies.append(Double(monotonicNanos() - packet.captureTime) / 1e6)
                decoded += 1
                if decoded == frames { done.fulfill() }
            } catch {
                XCTFail("解码失败：\(error)")
            }
        }
        client.start()
        wait(for: [connected], timeout: 5)

        let pool = try SyntheticPixels(width: width, height: height)
        for i in 0 ..< frames {
            encoder.encode(try pool.frame(i), forceKeyframe: i == 0 || i == 45)
            Thread.sleep(forTimeInterval: 1.0 / 60)
        }
        wait(for: [done], timeout: 15)
        client.cancel()

        XCTAssertGreaterThanOrEqual(keyframes, 2)
        XCTAssertEqual(decoder.decodedFrames, frames)
        let sorted = latencies.sorted()
        let p50 = sorted[sorted.count / 2], p95 = sorted[Int(Double(sorted.count) * 0.95)]
        let enc = encodeMs.sorted()[encodeMs.count / 2]
        print("M0-LOOPBACK codec=\(encoder.codec.label) \(width)x\(height) frames=\(frames) encode_p50=\(String(format: "%.2f", enc))ms capture→decoded p50=\(String(format: "%.2f", p50))ms p95=\(String(format: "%.2f", p95))ms")
        XCTAssertLessThan(p50, 50, "本机回环中位延迟应远低于 50ms")
    }
}

/// 生成移动色条的 BGRA 帧。
final class SyntheticPixels {
    let width: Int, height: Int
    let pool: CVPixelBufferPool

    init(width: Int, height: Int) throws {
        self.width = width
        self.height = height
        var pool: CVPixelBufferPool?
        let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey: width,
                                      kCVPixelBufferHeightKey: height, kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        self.pool = pool!
    }

    func frame(_ i: Int) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        let buffer = pb!
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt32.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer) / 4
        let colors: [UInt32] = [0xFFFF_0000, 0xFF00_FF00, 0xFF00_00FF, 0xFFFF_FF00, 0xFF00_FFFF, 0xFFFF_FFFF]
        let row = (0 ..< width).map { colors[(($0 + i * 12) / 120) % 6] }
        row.withUnsafeBufferPointer { src in
            for y in 0 ..< height { (base + y * stride).update(from: src.baseAddress!, count: width) }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }
}

final class TestDecoder {
    private var session: VTDecompressionSession?
    private var format: CMFormatDescription?
    private(set) var decodedFrames = 0

    init() throws {}

    func decode(_ sample: CMSampleBuffer) throws {
        let f = CMSampleBufferGetFormatDescription(sample)!
        if session == nil || format.map({ !CMFormatDescriptionEqual($0, otherFormatDescription: f) }) == true {
            if let session { VTDecompressionSessionInvalidate(session) }
            var s: VTDecompressionSession?
            let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: f, decoderSpecification: nil,
                                                      imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &s)
            guard status == noErr else { throw VideoCodecError.sessionCreate(status) }
            session = s
            format = f
        }
        var ok = false
        let status = VTDecompressionSessionDecodeFrame(session!, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            ok = status == noErr && image != nil
        }
        VTDecompressionSessionWaitForAsynchronousFrames(session!)
        guard status == noErr, ok else { throw VideoCodecError.sampleBuffer(status) }
        decodedFrames += 1
    }
}
