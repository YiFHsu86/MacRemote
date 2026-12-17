import Network
import XCTest
@testable import HostCore
@testable import RemoteKit

final class HostServerTests: XCTestCase {
    func testPairStreamReconnectAndRevoke() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macremote-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        var config = HostConfig()
        config.port = UInt16.random(in: 50000 ... 60000)
        config.synthetic = true
        config.name = "测试 Mac"
        let server = HostServer(config: config, store: FileDeviceStore(directory: dir))
        var link: PairingLink?
        let gotLink = expectation(description: "pairing link")
        server.onSnapshot = { s in
            if link == nil, s.running, let l = s.pairingLink { link = l; gotLink.fulfill() }
        }
        server.start()
        wait(for: [gotLink], timeout: 5)
        guard let link else { return }
        XCTAssertEqual(link.port, config.port)

        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: link.port)!)
        let deviceID = UUID()

        // 1. 配对：拿到长期密钥、HostInfo 和视频帧
        var deviceKey: Data?
        var frames = 0
        let paired = expectation(description: "paired")
        let video = expectation(description: "video")
        let builder = SampleBufferBuilder()
        let pairClient = RemoteConnection(endpoint: endpoint, handshake: ClientHandshake(mode: .pair, deviceID: deviceID, keyID: link.pairingID,
                                                                                          deviceName: "测试 iPhone", psk: link.secret))
        pairClient.onReady = { $0.send(.startStream(StreamRequest(maxLongEdge: 1280, fps: 30))) }
        pairClient.onControl = { m in
            if case .pairAccepted(let p) = m { deviceKey = p.deviceKey; XCTAssertEqual(p.macID, link.macID); paired.fulfill() }
        }
        pairClient.onVideo = { data in
            guard let p = try? VideoPacket.decode(data) else { return XCTFail("视频包无法解析") }
            if (try? builder.makeSampleBuffer(p)) == nil { XCTFail("无法组装样本") }
            XCTAssertLessThanOrEqual(Int(max(p.width, p.height)), 1280)
            pairClient.send(.frameAck(seq: p.seq))
            frames += 1
            if frames == 20 { video.fulfill() }
        }
        pairClient.start()
        wait(for: [paired, video], timeout: 10)
        pairClient.cancel()

        // 2. 一次性配对码已失效
        let reuse = RemoteConnection(endpoint: endpoint, handshake: ClientHandshake(mode: .pair, deviceID: UUID(), keyID: link.pairingID,
                                                                                     deviceName: "x", psk: link.secret))
        let expired = expectation(description: "pairing expired")
        reuse.onClose = { XCTAssertEqual($0, .rejected(RejectReason.pairingExpired)); expired.fulfill() }
        reuse.start()
        wait(for: [expired], timeout: 5)

        // 3. 用长期密钥常规连接
        guard let deviceKey else { return }
        let normal = RemoteConnection(endpoint: endpoint, handshake: ClientHandshake(mode: .normal, deviceID: deviceID, keyID: deviceID,
                                                                                      deviceName: "测试 iPhone", psk: deviceKey))
        let info = expectation(description: "host info")
        let bye = expectation(description: "revoked")
        normal.onControl = { m in
            if case .hostInfo(let h) = m, h.name == "测试 Mac" { info.fulfill() }
            if case .bye(let r) = m, r == RejectReason.revoked { bye.fulfill() }
        }
        normal.start()
        wait(for: [info], timeout: 5)

        // 4. 撤销后被踢下线，且无法再连
        server.revoke(deviceID)
        wait(for: [bye], timeout: 5)
        let again = RemoteConnection(endpoint: endpoint, handshake: ClientHandshake(mode: .normal, deviceID: deviceID, keyID: deviceID,
                                                                                     deviceName: "x", psk: deviceKey))
        let rejected = expectation(description: "rejected after revoke")
        again.onClose = { XCTAssertEqual($0, .rejected(RejectReason.unknownDevice)); rejected.fulfill() }
        again.start()
        wait(for: [rejected], timeout: 5)
        server.stop()
    }
}

final class HostFeatureTests: XCTestCase {
    func testClipboardSyncBothWaysAndUnlockMessage() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macremote-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        var config = HostConfig()
        config.port = UInt16.random(in: 50000 ... 60000)
        config.synthetic = true
        config.downloadsDirectory = dir.appendingPathComponent("Downloads")
        let clipboard = MemoryClipboard()
        let server = HostServer(config: config, store: FileDeviceStore(directory: dir), clipboard: clipboard)
        var link: PairingLink?
        let gotLink = expectation(description: "link")
        server.onSnapshot = { s in if link == nil, s.running, let l = s.pairingLink { link = l; gotLink.fulfill() } }
        server.start()
        wait(for: [gotLink], timeout: 5)
        guard let link else { return }

        let client = RemoteConnection(endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: link.port)!),
                                      handshake: ClientHandshake(mode: .pair, deviceID: UUID(), keyID: link.pairingID, deviceName: "t", psk: link.secret))
        let info = expectation(description: "hostInfo with clipboardSync")
        let fromMac = expectation(description: "clipboard from mac")
        let unlockReply = expectation(description: "unlock reply")
        client.onControl = { m in
            switch m {
            case .hostInfo(let h) where h.clipboardSync == true && h.locked == false: info.fulfill()
            case .clipboard("来自 Mac"): fromMac.fulfill()
            case .unlockResult: unlockReply.fulfill()
            default: break
            }
        }
        client.start()
        wait(for: [info], timeout: 5)

        client.send(.clipboard("来自 iPhone"))
        let applied = expectation(description: "applied on mac")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            XCTAssertEqual(clipboard.read(), .text("来自 iPhone"))
            applied.fulfill()
        }
        wait(for: [applied], timeout: 2)

        clipboard.write(.text("来自 Mac"))
        client.send(.unlock(password: "secret"))
        wait(for: [fromMac, unlockReply], timeout: 3)

        server.clipboardSync = false
        client.cancel()
        server.stop()
    }
}

final class HostV3Tests: XCTestCase {
    func testCursorFileImageClipboardAndApps() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macremote-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        var config = HostConfig()
        config.port = UInt16.random(in: 50000 ... 60000)
        config.synthetic = true
        config.downloadsDirectory = dir.appendingPathComponent("Downloads")
        let clipboard = MemoryClipboard()
        let server = HostServer(config: config, store: FileDeviceStore(directory: dir), clipboard: clipboard)
        var link: PairingLink?
        let gotLink = expectation(description: "link")
        server.onSnapshot = { s in if link == nil, s.running, let l = s.pairingLink { link = l; gotLink.fulfill() } }
        server.start()
        wait(for: [gotLink], timeout: 5)
        guard let link else { return }

        let client = RemoteConnection(endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: link.port)!),
                                      handshake: ClientHandshake(mode: .pair, deviceID: UUID(), keyID: link.pairingID, deviceName: "t", psk: link.secret))
        let ready = expectation(description: "ready")
        let cursorMoved = expectation(description: "cursor at 0.25,0.75")
        let cursorShape = expectation(description: "cursor image")
        let fileDone = expectation(description: "file saved")
        let imageFromMac = expectation(description: "image from mac")
        let apps = expectation(description: "apps")
        let fileID = UUID()
        let payload = randomBytes(FileChunk.size * 2 + 1234)
        var acks: [Int] = []
        cursorShape.assertForOverFulfill = false
        client.onReady = { _ in ready.fulfill() }
        client.onControl = { m in
            switch m {
            case .cursor(let c) where abs(c.x - 0.25) < 0.01 && abs(c.y - 0.75) < 0.01: cursorMoved.fulfill()
            case .cursorImage(let img) where !img.png.isEmpty: cursorShape.fulfill()
            case .fileAck(let id, let index) where id == fileID: acks.append(index)
            case .fileResult(let id, let ok, let message) where id == fileID:
                XCTAssertTrue(ok, message)
                fileDone.fulfill()
            case .clipboardImage(let d) where d == Data([1, 2, 3]): imageFromMac.fulfill()
            case .apps(let list) where !list.isEmpty: apps.fulfill()
            default: break
            }
        }
        client.start()
        wait(for: [ready], timeout: 5)
        client.send(.startStream(StreamRequest(maxLongEdge: 640, fps: 30, localCursor: true)))
        client.send(.input(.moveTo(x: 0.25, y: 0.75)))
        let chunks = stride(from: 0, to: payload.count, by: FileChunk.size).map { payload.subdata(in: $0 ..< min($0 + FileChunk.size, payload.count)) }
        for (i, c) in chunks.enumerated() {
            client.send(.fileChunk(FileChunk(id: fileID, name: "../照片.jpg", index: i, total: chunks.count, data: c)))
        }
        client.send(.clipboardImage(Data([9, 9])))
        client.send(.requestApps)
        wait(for: [cursorMoved, cursorShape, fileDone, apps], timeout: 10)

        XCTAssertEqual(acks, [0, 1, 2])
        let saved = config.downloadsDirectory.appendingPathComponent("照片.jpg")
        XCTAssertEqual(try Data(contentsOf: saved), payload, "文件名应去掉路径成分，内容一致")
        XCTAssertEqual(clipboard.read(), .image(Data([9, 9])))
        clipboard.write(.image(Data([1, 2, 3])))
        wait(for: [imageFromMac], timeout: 3)
        client.cancel()
        server.stop()
    }
}
