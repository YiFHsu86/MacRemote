import Network
import XCTest
@testable import RemoteKit

final class LargeMessageTests: XCTestCase {
    func testCipherLargePayload() throws {
        let psk = randomBytes(32), device = UUID()
        let client = ClientHandshake(mode: .normal, deviceID: device, keyID: device, deviceName: "x", psk: psk)
        let server = try ServerHandshake(clientHelloBytes: client.helloBytes, macID: UUID()) { _ in psk }
        let (finish, c, _) = try client.handle(serverHello: server.serverHelloBytes)
        let s = try server.finish(clientFinish: finish)
        let big = randomBytes(3_000_000)
        XCTAssertEqual(try c.open(try s.seal(big, type: 0x20), type: 0x20), big)
    }

    func testLargeControlMessageOverLoopback() throws {
        let server = try LoopbackTests.TestServer()
        let device = UUID(), psk = randomBytes(32)
        server.keys[device] = psk
        let big = String(repeating: "图标数据", count: 300_000)
        server.onReady = { c in
            c.sendVideo(randomBytes(10))
            c.send(.notice("small"))
            c.send(.clipboard(big))
            c.send(.notice("after"))
        }
        let port = try server.start()
        let got = expectation(description: "big + after")
        var seen: [String] = []
        let hs = ClientHandshake(mode: .normal, deviceID: device, keyID: device, deviceName: "t", psk: psk)
        let client = RemoteConnection(endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!), handshake: hs)
        client.onControl = { m in
            switch m {
            case .clipboard(let s): seen.append(s == big ? "big" : "corrupt")
            case .notice(let n): seen.append(n)
            default: break
            }
            if seen.count == 3 { got.fulfill() }
        }
        client.start()
        wait(for: [got], timeout: 10)
        XCTAssertEqual(seen, ["small", "big", "after"], "客户端没挂 onVideo 时视频帧也必须推进计数器")
    }
}
