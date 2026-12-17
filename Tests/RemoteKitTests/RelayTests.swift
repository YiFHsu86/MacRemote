import Network
import XCTest
@testable import HostCore
@testable import RemoteKit

/// 在本机拉起 Relay/macremote_relay.py，验证经中继配对、推流、离线与口令错误。
final class RelayTests: XCTestCase {
    var relayProcess: Process?
    var relayPort: UInt16 = 0
    let token = "test-token-\(UUID().uuidString.prefix(8))"

    override func setUpWithError() throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Relay/macremote_relay.py")
        guard FileManager.default.fileExists(atPath: script.path) else { throw XCTSkip("找不到中继脚本") }
        relayPort = UInt16.random(in: 40000 ... 49000)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = [script.path, "--host", "127.0.0.1", "--port", String(relayPort), "--token", token, "--quiet"]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        relayProcess = p
        let ready = expectation(description: "relay ready")
        out.fileHandleForReading.readabilityHandler = { h in
            if String(decoding: h.availableData, as: UTF8.self).contains("relay ready") {
                h.readabilityHandler = nil
                ready.fulfill()
            }
        }
        wait(for: [ready], timeout: 10)
    }

    override func tearDown() {
        relayProcess?.terminate()
        relayProcess?.waitUntilExit()
    }

    private func makeServer(token: String) throws -> (HostServer, PairingLink, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macremote-test-\(UUID())")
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
        server.configureRelay(address: "127.0.0.1:\(relayPort)", token: token)
        return (server, link!, dir)
    }

    private func waitRelayState(_ server: HostServer, _ check: @escaping (RelayAgent.State) -> Bool) {
        let e = expectation(description: "relay state")
        var done = false
        server.onSnapshot = { s in if !done, check(s.relayState) { done = true; e.fulfill() } }
        server.requestSnapshot()
        wait(for: [e], timeout: 8)
    }

    func testPairAndStreamThroughRelay() throws {
        let (server, link, dir) = try makeServer(token: token)
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        waitRelayState(server) { $0 == .online }

        // 配对链接应带上中继地址
        let fresh = expectation(description: "link with relay")
        server.onSnapshot = { s in if s.pairingLink?.relay == "127.0.0.1:\(self.relayPort)" { fresh.fulfill(); server.onSnapshot = nil } }
        server.requestSnapshot()
        wait(for: [fresh], timeout: 3)

        let q = DispatchQueue(label: "phone")
        let dialed = expectation(description: "dialed")
        var conn: NWConnection?
        _ = RelayDialer.dial("127.0.0.1:\(relayPort)", macID: link.macID, queue: q) { r in
            if case .success(let nw) = r { conn = nw } else { XCTFail("拨号失败 \(r)") }
            dialed.fulfill()
        }
        wait(for: [dialed], timeout: 8)
        guard let conn else { return }

        let hs = ClientHandshake(mode: .pair, deviceID: UUID(), keyID: link.pairingID, deviceName: "relay-phone", psk: link.secret)
        let client = RemoteConnection(connection: conn, role: .client(hs), queue: q)
        let paired = expectation(description: "paired")
        let video = expectation(description: "video via relay")
        let relayInfo = expectation(description: "hostInfo has relay")
        var frames = 0
        client.onReady = { $0.send(.startStream(StreamRequest(maxLongEdge: 640, fps: 30))) }
        client.onControl = { m in
            if case .pairAccepted = m { paired.fulfill() }
            if case .hostInfo(let h) = m, h.relay == "127.0.0.1:\(self.relayPort)" { relayInfo.fulfill() }
        }
        relayInfo.assertForOverFulfill = false
        client.onVideo = { data in
            guard let p = try? VideoPacket.decode(data) else { return }
            client.send(.frameAck(seq: p.seq))
            frames += 1
            if frames == 15 { video.fulfill() }
        }
        client.start(timeout: 8, alreadyConnected: true)
        wait(for: [paired, relayInfo, video], timeout: 10)

        let active = expectation(description: "server sees relay route")
        server.onSnapshot = { s in if s.active?.kind == .relay { active.fulfill(); server.onSnapshot = nil } }
        server.requestSnapshot()
        wait(for: [active], timeout: 3)
        client.cancel()
    }

    func testOfflineMacAndWrongToken() throws {
        // Mac 不在线
        let q = DispatchQueue(label: "phone")
        let offline = expectation(description: "offline")
        _ = RelayDialer.dial("127.0.0.1:\(relayPort)", macID: UUID(), queue: q) { r in
            if case .failure(let e) = r { XCTAssertTrue("\(e)".contains("没有连上中继"), "\(e)") } else { XCTFail("应失败") }
            offline.fulfill()
        }
        wait(for: [offline], timeout: 5)

        // 口令错误：Mac 端报错且不重试
        let (server, _, dir) = try makeServer(token: "wrong")
        defer { server.stop(); try? FileManager.default.removeItem(at: dir) }
        waitRelayState(server) { if case .failed(let m) = $0 { return m.contains("口令") } else { return false } }
    }

    func testRelayAddressParsing() {
        XCTAssertEqual(RelayProtocol.parse("1.2.3.4:5000")?.port, 5000)
        XCTAssertEqual(RelayProtocol.parse("relay.example.com")?.port, RelayProtocol.defaultPort)
        XCTAssertEqual(RelayProtocol.parse("[2001:db8::1]:47421")?.host, "2001:db8::1")
        XCTAssertNil(RelayProtocol.parse("  "))
        let link = PairingLink(macID: UUID(), macName: "m", addresses: ["192.168.1.2"], port: 1, pairingID: UUID(), secret: randomBytes(32), relay: "vps.example.com:47421")
        XCTAssertEqual(PairingLink(url: link.url)?.relay, "vps.example.com:47421")
        XCTAssertEqual(NetworkInfo.classify(NetworkInfo.relayLabel), .relay)
    }
}
