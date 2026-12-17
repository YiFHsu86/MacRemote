import CryptoKit
import XCTest
@testable import RemoteKit

final class ProtocolTests: XCTestCase {
    func testFrameDecoderHandlesArbitrarySplits() throws {
        let frames = [(UInt8(0x20), Data("hello".utf8)), (UInt8(0x21), Data()), (UInt8(0x21), randomBytes(5000))]
        let stream = frames.reduce(Data()) { $0 + FrameCodec.encode(type: $1.0, payload: $1.1) }
        for chunk in [1, 3, 7, 4096] {
            var decoder = FrameDecoder()
            var out: [(UInt8, Data)] = []
            var i = 0
            while i < stream.count {
                decoder.append(stream.subdata(in: i ..< min(i + chunk, stream.count)))
                while let f = try decoder.next() { out.append((f.type, f.payload)) }
                i += chunk
            }
            XCTAssertEqual(out.map(\.0), frames.map(\.0))
            XCTAssertEqual(out.map(\.1), frames.map(\.1))
        }
    }

    func testFrameLengthLimit() {
        var decoder = FrameDecoder(limit: 10)
        decoder.append(FrameCodec.encode(type: 1, payload: Data(count: 11)))
        XCTAssertThrowsError(try decoder.next())
    }

    func testHandshakeDerivesMatchingCiphers() throws {
        let psk = randomBytes(32), device = UUID(), mac = UUID()
        let client = ClientHandshake(mode: .normal, deviceID: device, keyID: device, deviceName: "iPhone 测试", psk: psk)
        let server = try ServerHandshake(clientHelloBytes: client.helloBytes, macID: mac) { hello in
            XCTAssertEqual(hello.deviceID, device)
            XCTAssertEqual(hello.deviceName, "iPhone 测试")
            return psk
        }
        let (finish, clientCipher, macID) = try client.handle(serverHello: server.serverHelloBytes)
        XCTAssertEqual(macID, mac)
        let serverCipher = try server.finish(clientFinish: finish)

        for i in 0 ..< 5 {
            let msg = Data("up \(i)".utf8)
            XCTAssertEqual(try serverCipher.open(try clientCipher.seal(msg, type: 0x20), type: 0x20), msg)
            let down = randomBytes(100 + i)
            XCTAssertEqual(try clientCipher.open(try serverCipher.seal(down, type: 0x21), type: 0x21), down)
        }
    }

    func testHandshakeRejectsWrongKey() throws {
        let device = UUID()
        let client = ClientHandshake(mode: .normal, deviceID: device, keyID: device, deviceName: "x", psk: randomBytes(32))
        let server = try ServerHandshake(clientHelloBytes: client.helloBytes, macID: UUID()) { _ in randomBytes(32) }
        XCTAssertThrowsError(try client.handle(serverHello: server.serverHelloBytes)) {
            XCTAssertEqual($0 as? HandshakeError, .badConfirmation)
        }
        XCTAssertThrowsError(try server.finish(clientFinish: randomBytes(32)))
    }

    func testUnknownKeyThrows() {
        let device = UUID()
        let client = ClientHandshake(mode: .normal, deviceID: device, keyID: device, deviceName: "x", psk: randomBytes(32))
        XCTAssertThrowsError(try ServerHandshake(clientHelloBytes: client.helloBytes, macID: UUID()) { _ in nil })
    }

    func testCipherRejectsTamperReplayAndTypeSwap() throws {
        let psk = randomBytes(32), device = UUID()
        let client = ClientHandshake(mode: .pair, deviceID: device, keyID: UUID(), deviceName: "x", psk: psk)
        let server = try ServerHandshake(clientHelloBytes: client.helloBytes, macID: UUID()) { _ in psk }
        let (finish, c, _) = try client.handle(serverHello: server.serverHelloBytes)
        let s = try server.finish(clientFinish: finish)

        var sealed = try c.seal(Data("abc".utf8), type: 0x20)
        sealed[0] ^= 1
        XCTAssertThrowsError(try s.open(sealed, type: 0x20))

        let c2 = try c.seal(Data("second".utf8), type: 0x20)
        XCTAssertThrowsError(try s.open(c2, type: 0x21), "类型被改应失败")
    }

    func testCipherRejectsReplay() throws {
        let psk = randomBytes(32), device = UUID()
        let client = ClientHandshake(mode: .normal, deviceID: device, keyID: device, deviceName: "x", psk: psk)
        let server = try ServerHandshake(clientHelloBytes: client.helloBytes, macID: UUID()) { _ in psk }
        let (finish, c, _) = try client.handle(serverHello: server.serverHelloBytes)
        let s = try server.finish(clientFinish: finish)
        let first = try c.seal(Data("one".utf8), type: 0x20)
        XCTAssertEqual(try s.open(first, type: 0x20), Data("one".utf8))
        XCTAssertThrowsError(try s.open(first, type: 0x20), "重放应失败")
    }

    func testPairingLinkRoundTrip() throws {
        let link = PairingLink(macID: UUID(), macName: "Hsu 的 Mac mini", addresses: ["192.168.1.36", "100.101.102.103"], port: 47420,
                               pairingID: UUID(), secret: randomBytes(32))
        XCTAssertEqual(PairingLink(url: link.url), link)
        XCTAssertEqual(PairingLink(string: "  \(link.url.absoluteString)\n"), link)
        XCTAssertNil(PairingLink(string: "macremote://pair?v=2"))
        XCTAssertNil(PairingLink(string: "https://example.com"))
    }

    func testControlMessagesRoundTrip() throws {
        let messages: [ControlMessage] = [
            .startStream(StreamRequest(maxLongEdge: 1920, fps: 60, displayID: 3)),
            .input(.moveBy(dx: 1.5, dy: -2)),
            .input(.button(.right, down: true, clickCount: 2, modifiers: [.command, .shift])),
            .input(.key(code: 8, down: false, modifiers: .command)),
            .input(.text("你好 world")),
            .input(.scroll(dx: 0, dy: 12)),
            .frameAck(seq: 99), .requestKeyframe, .ping(123), .bye("x"),
            .pairAccepted(PairAccepted(macID: UUID(), macName: "m", deviceKey: randomBytes(32))),
        ]
        for m in messages { XCTAssertEqual(try MessageCoding.decode(try MessageCoding.encode(m)), m) }
    }

    func testVideoPacketRoundTrip() throws {
        let p = VideoPacket(seq: 7, captureTime: 123_456_789, isKeyframe: true, codec: .hevc, width: 1920, height: 1080,
                            parameterSets: [randomBytes(20), randomBytes(8), randomBytes(4)], data: randomBytes(3000))
        XCTAssertEqual(try VideoPacket.decode(p.encode()), p)
        var q = p
        q.isKeyframe = false
        q.parameterSets = []
        XCTAssertEqual(try VideoPacket.decode(q.encode()), q)
    }

    func testKeyCodes() {
        XCTAssertEqual(KeyCodes.keyCode(for: "c")?.code, 8)
        XCTAssertEqual(KeyCodes.keyCode(for: "C")?.shift, true)
        XCTAssertEqual(KeyCodes.keyCode(for: "?")?.code, 44)
        XCTAssertEqual(KeyCodes.keyCode(for: "?")?.shift, true)
        XCTAssertNil(KeyCodes.keyCode(for: "中"))
        XCTAssertEqual(KeyCodes.keyCode(hidUsage: 0x04), 0)
        XCTAssertEqual(KeyCodes.keyCode(hidUsage: 0x27), 29)
        XCTAssertEqual(KeyCodes.keyCode(hidUsage: 0x52), SpecialKey.up.keyCode)
    }

    func testAddressClassification() {
        XCTAssertEqual(NetworkInfo.classify("192.168.1.36"), .lan)
        XCTAssertEqual(NetworkInfo.classify("10.0.0.2"), .lan)
        XCTAssertEqual(NetworkInfo.classify("172.20.1.1"), .lan)
        XCTAssertEqual(NetworkInfo.classify("100.64.0.1"), .tailscale)
        XCTAssertEqual(NetworkInfo.classify("100.127.255.1"), .tailscale)
        XCTAssertEqual(NetworkInfo.classify("100.128.0.1"), .other)
        XCTAssertEqual(NetworkInfo.classify("mini.tail1234.ts.net"), .tailscale)
        XCTAssertEqual(NetworkInfo.classify("example.com"), .other)
        XCTAssertFalse(NetworkInfo.localIPv4Addresses().contains("127.0.0.1"))
    }
}

final class CompatibilityTests: XCTestCase {
    func testNewMessagesRoundTrip() throws {
        let messages: [ControlMessage] = [
            .clipboard("复制的文字 ✓"), .power(.lock), .power(.sleep), .unlock(password: "p@ss 中文"),
            .unlockResult(success: false, message: "x"),
            .startStream(StreamRequest(maxLongEdge: 1920, fps: 60, virtualDisplay: VirtualDisplaySpec(width: 1200, height: 900))),
        ]
        for m in messages { XCTAssertEqual(try MessageCoding.decode(try MessageCoding.encode(m)), m) }
    }

    func testOldHostInfoStillDecodes() throws {
        // 0.1.0 的 HostInfo 没有 locked / virtualDisplayID / clipboardSync。
        let old = #"{"hostInfo":{"_0":{"macID":"6F1A1E0A-1111-2222-3333-444455556666","name":"m","version":"0.1.0","displays":[],"inputAllowed":true,"screenPermission":true,"accessibilityPermission":true,"addresses":[],"port":47420}}}"#
        guard case .hostInfo(let info) = try MessageCoding.decode(Data(old.utf8)) else { return XCTFail() }
        XCTAssertNil(info.locked)
        let oldStream = #"{"startStream":{"_0":{"maxLongEdge":1280,"fps":30}}}"#
        guard case .startStream(let req) = try MessageCoding.decode(Data(oldStream.utf8)) else { return XCTFail() }
        XCTAssertNil(req.virtualDisplay)
    }

    func testUnknownMessageIsIgnoredNotFatal() throws {
        XCTAssertThrowsError(try MessageCoding.decode(Data(#"{"futureThing":{}}"#.utf8)))
    }

    func testVirtualDisplaySpecNormalized() {
        let n = VirtualDisplaySpec(width: 1203, height: 100).normalized
        XCTAssertEqual(n.width, 1800)
        XCTAssertEqual(n.height, 600)
        let portrait = VirtualDisplaySpec(width: 603, height: 780).normalized
        XCTAssertEqual(portrait.width, 800)
        XCTAssertEqual(portrait.height, 1032)
        let landscape = VirtualDisplaySpec(width: 1200, height: 500).normalized
        XCTAssertEqual(landscape.width, 1440)
        XCTAssertEqual(landscape.height, 600)
        let big = VirtualDisplaySpec(width: 8000, height: 4000).normalized
        XCTAssertEqual(big.width, 3840)
        XCTAssertEqual(big.height, 1920)
    }
}

final class V3MessageTests: XCTestCase {
    func testV3MessagesRoundTrip() throws {
        let messages: [ControlMessage] = [
            .cursor(CursorPosition(x: 0.25, y: 0.75, visible: true)),
            .cursorImage(CursorImage(png: randomBytes(100), hotX: 4, hotY: 4, width: 17, height: 23)),
            .clipboardImage(randomBytes(2000)),
            .fileChunk(FileChunk(id: UUID(), name: "照片.HEIC", index: 3, total: 9, data: randomBytes(1000))),
            .fileAck(id: UUID(), index: 3), .fileResult(id: UUID(), success: true, message: "ok"),
            .requestApps, .apps([AppEntry(id: "/Applications/Safari.app", name: "Safari", bundleID: "com.apple.Safari", running: true, active: false, icon: nil)]),
            .openApp(path: "/Applications/Safari.app"),
            .startStream(StreamRequest(maxLongEdge: 1920, fps: 60, localCursor: true)),
        ]
        for m in messages { XCTAssertEqual(try MessageCoding.decode(try MessageCoding.encode(m)), m) }
    }
}
