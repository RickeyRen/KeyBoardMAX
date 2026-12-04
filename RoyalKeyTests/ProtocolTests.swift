import XCTest
@testable import RoyalKey

/// 期望值来自 2026-11-29 在真机上抓到的报文
final class ProtocolTests: XCTestCase {
    func testQueryChecksum() {
        // GET_REV：80 00 00 00 00 00 00 7F
        XCTAssertEqual(Array(Proto.query(.getRev).prefix(8)), [0x80, 0, 0, 0, 0, 0, 0, 0x7F])
        XCTAssertEqual(Proto.query(.getRev).count, 64)
        // GET_KEYMATRIX 第 3 页：255 - (0x89 + 3) = 0x73
        XCTAssertEqual(Proto.query(.getKeyMatrix, [0, 3])[7], 0x73)
    }

    func testLightDecodeRealResponse() throws {
        // 真机回应：87 04 03 02 08 ff 00 00 → 波浪、速度 1、亮度 2、炫彩、红色
        let s = try XCTUnwrap(LightSetting.decode([0x87, 0x04, 0x03, 0x02, 0x08, 0xFF, 0x00, 0x00]))
        XCTAssertEqual(s.mode, 4)
        XCTAssertEqual(s.speed, 1)
        XCTAssertEqual(s.brightness, 2)
        XCTAssertTrue(s.rainbow)
        XCTAssertEqual(s.option, 0)
        XCTAssertEqual(s.color, RGB(r: 255, g: 0, b: 0))
    }

    func testLightEncodeMatchesVerifiedWrite() {
        // 真机验证过的写入：07 04 03 03 08 ff 00 00 + bit8 校验
        var s = LightSetting(mode: 4, speed: 1, brightness: 3, rainbow: true, option: 0, color: RGB(r: 255, g: 0, b: 0))
        let p = s.encode(side: false)
        XCTAssertEqual(Array(p.prefix(8)), [0x07, 0x04, 0x03, 0x03, 0x08, 0xFF, 0x00, 0x00])
        let sum = p[0..<8].reduce(0) { $0 + Int($1) }
        XCTAssertEqual(p[8], UInt8(255 - (sum & 0xFF)))

        s.color = .white
        s.rainbow = false
        let w = s.encode(side: true)
        XCTAssertEqual(w[0], 0x08)
        XCTAssertEqual(Array(w[4...7]), [0x07, 0xFA, 0xFF, 0xFA])
    }

    func testLightRoundTrip() {
        let s = LightSetting(mode: 15, speed: 3, brightness: 4, rainbow: false, option: 1, color: RGB(r: 10, g: 20, b: 30))
        let p = s.encode(side: false)
        var resp = Array(p.prefix(8)); resp[0] = 0x87
        XCTAssertEqual(LightSetting.decode(resp), s)
    }

    func testKBOptions() {
        var o = KBOptions()
        o.winLock = true
        o.macMode = true
        o.wasdArrowSwap = true
        XCTAssertEqual(o.raw2, 0b0000_1101)
        o.macMode = false
        XCTAssertEqual(o.raw2, 0b0000_1001)
        let p = o.encode(profile: 1)
        XCTAssertEqual(Array(p.prefix(3)), [0x06, 1, 0b1001])
    }

    func testKeyActionCoding() {
        let samples: [[UInt8]] = [
            [0, 0, 0x29, 0], [0, 0, 0, 0], [0, 0xE0, 0x2C, 0], [3, 0, 205, 0],
            [3, 0, 146, 1], [1, 0, 240, 0], [9, 0, 2, 0], [10, 1, 0, 0],
        ]
        for b in samples {
            XCTAssertEqual(KeyAction(bytes: b).bytes, b)
        }
        XCTAssertEqual(KeyAction(bytes: [3, 0, 146, 1]), .media(0x192))
        XCTAssertEqual(KeyAction(bytes: [0, 0xE0, 0x2C, 0]).label, "左 Ctrl+空格")
    }

    func testMatrixWritePackets() {
        let m = (0..<512).map { UInt8($0 & 0xFF) }
        let pkts = Proto.matrixWritePackets(profile: 2, matrix: m)
        XCTAssertEqual(pkts.count, 9)
        XCTAssertEqual(Array(pkts[0].prefix(5)), [0x09, 2, 0xF8, 1, 0])
        XCTAssertEqual(pkts[0][7], 0xFB)  // 255 - ((0x09+2+0xF8+1) & 0xFF)
        XCTAssertEqual(Array(pkts[1][8...9]), [56, 57])
        XCTAssertEqual(pkts[8][8], 0xC0)  // 第 448 字节
        XCTAssertTrue(pkts.allSatisfy { $0.count == 64 })
    }

    func testLayoutSlots() {
        let l = KeyboardLayout.y98
        XCTAssertEqual(l.keys.count, 98)
        let esc = l.keys.first { $0.name == "Esc" }!
        XCTAssertEqual(l.slot(for: esc), 0)
        let mapped = l.keys.compactMap { l.slot(for: $0) }
        XCTAssertEqual(mapped.count, 97, "除了 FN 之外每个键都应该能在默认表里找到")
        XCTAssertEqual(Set(mapped).count, mapped.count, "不能有两个键对应同一个槽位")
    }

    func testSleepEncoding() {
        let s = SleepTimes(bluetooth: 300, wireless: 120, deepBluetooth: 1800, deepWireless: 3600)
        let p = s.encode()
        XCTAssertEqual(p[0], 0x12)
        XCTAssertEqual(Array(p[8...15]), [0x2C, 0x01, 0x78, 0x00, 0x08, 0x07, 0x10, 0x0E])
        var resp = [UInt8](repeating: 0, count: 16)
        resp[0] = 0x92
        resp.replaceSubrange(1...8, with: p[8...15])
        XCTAssertEqual(SleepTimes.decode(resp), s)
    }

    func testModeSourcePackets() {
        let q = ModeSourceState.query()
        XCTAssertEqual(Array(q.prefix(5)), [0x3A, 0, 0, 0, 0xEE])
        XCTAssertEqual(q[0..<8].reduce(0) { $0 + Int($1) } & 0xFF, 0xFF)
        let s = ModeSourceState.set(.hotkeyOnly)
        XCTAssertEqual(Array(s.prefix(5)), [0x3A, 1, 2, 0, 0xEE])
        XCTAssertEqual(s[0..<8].reduce(0) { $0 + Int($1) } & 0xFF, 0xFF)
    }

    func testModeSourceDecode() {
        // 自制固件：[2]=来源 [3]=快捷键模式 [4]=当前模式
        XCTAssertEqual(ModeSourceState.decode([0x3A, 0, 2, 4, 4, 0, 0, 0]), ModeSourceState(source: .hotkeyOnly, current: 4))
        XCTAssertEqual(ModeSourceState.decode([0x3A, 0, 0, 5, 2, 0, 0, 0])?.currentName(soc: false), "蓝牙 2")
        // SoC 版（909_v109 补丁）：[3] 快捷键模式 5/6/7，[4] 0–4 蓝牙通道、5 2.4G、6 有线；真机读到 3A 00 02 FF 06
        let soc = ModeSourceState.decode([0x3A, 0, 2, 0xFF, 6, 0, 0, 0xD7])
        XCTAssertEqual(soc, ModeSourceState(source: .hotkeyOnly, current: 6))
        XCTAssertEqual(soc?.currentName(soc: true), "有线")
        XCTAssertEqual(ModeSourceState(source: .both, current: 5).currentName(soc: true), "2.4G")
        XCTAssertEqual(ModeSourceState(source: .both, current: 0).currentName(soc: true), "蓝牙 1")
        // 原厂固件：哨兵原样留着
        XCTAssertNil(ModeSourceState.decode([0x3A, 0, 0, 0, 0xEE, 0, 0, 0]))
        XCTAssertNil(ModeSourceState.decode([0x80, 0, 0, 0, 4]))
        XCTAssertNil(ModeSourceState.decode([0x3A, 0, 7, 0, 4]))
    }

    func testModeSourceScanCountAndDecode() {
        let cmd = Proto.Cmd.modeSource.rawValue
        // 原厂固件：字节 4 原样留着哨兵，什么都不支持
        var stock = [UInt8](repeating: 0, count: 16); stock[0] = cmd; stock[4] = ModeSourceState.sentinel
        XCTAssertNil(ModeSourceState.decode(stock))
        XCTAssertNil(ModeSourceState.scanCount(stock))
        // 增强固件：源 = 0，当前模式 = 4（老版有线），扫键计数 0x01020304，小端
        var r = [UInt8](repeating: 0, count: 16); r[0] = cmd; r[2] = 0; r[4] = 4
        r[8] = 0x04; r[9] = 0x03; r[10] = 0x02; r[11] = 0x01
        XCTAssertEqual(ModeSourceState.scanCount(r), 0x0102_0304)
        XCTAssertEqual(ModeSourceState.decode(r)?.current, 4)
        // 计数位置还是哨兵：早期增强固件没有扫键计数
        r[8...11] = [0xEE, 0xEE, 0xEE, 0xEE]
        XCTAssertNil(ModeSourceState.scanCount(r))
    }

    func testCurrentModeNames() throws {
        var r = [UInt8](repeating: 0, count: 16); r[0] = Proto.Cmd.modeSource.rawValue
        r[4] = 6
        let soc = try XCTUnwrap(ModeSourceState.decode(r))
        XCTAssertEqual(soc.currentName(soc: true), "有线")
        r[4] = 5
        XCTAssertEqual(try XCTUnwrap(ModeSourceState.decode(r)).currentName(soc: true), "2.4G")
        r[4] = 0
        XCTAssertEqual(try XCTUnwrap(ModeSourceState.decode(r)).currentName(soc: false), "2.4G")
        XCTAssertEqual(try XCTUnwrap(ModeSourceState.decode(r)).currentName(soc: true), "蓝牙 1")
    }
}
