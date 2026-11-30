import XCTest
@testable import RoyalKey

final class FirmwareImageTests: XCTestCase {
    /// 按 v410 的结构造一个假固件：入口是 `ldr r0,[pc]; bx r0`，侧灯默认值在 0x27E20
    private func synthetic(size: Int = 0x2D120) -> [UInt8] {
        var b = [UInt8](repeating: 0xFF, count: size)
        b.replaceSubrange(0..<8, with: [0x00, 0x48, 0x00, 0x47, 0x01, 0x04, 0x00, 0x01])            // → 0x1000401
        b.replaceSubrange(0x10000..<0x10008, with: [0x00, 0x48, 0x00, 0x47, 0x01, 0x04, 0x01, 0x01]) // → 0x1010401
        if size >= 0x27E27 { b.replaceSubrange(0x27E20..<0x27E27, with: [0x01, 0x03, 0x04, 0x08, 0xFF, 0xFF, 0xFF]) }
        return b
    }

    func testRejectsGarbage() {
        XCTAssertThrowsError(try FirmwareImage(raw: [UInt8](repeating: 0, count: 0x20000)))
        XCTAssertThrowsError(try FirmwareImage(raw: [1, 2, 3])) { XCTAssertEqual($0 as? FirmwareImage.Failure, .tooSmall(3)) }
    }

    func testCompressedRoundTrip() throws {
        let img = try FirmwareImage(raw: synthetic())
        let file = try img.compressedFileData()
        XCTAssertLessThan(file.count, img.raw.count)
        XCTAssertEqual(try FirmwareImage(fileData: file), img)
        // 已解压的文件也能直接读
        XCTAssertEqual(try FirmwareImage(fileData: Data(img.raw)), img)
    }

    func testDefaultSideLight() throws {
        var img = try FirmwareImage(raw: synthetic())
        let s = try XCTUnwrap(img.defaultSideLight)
        XCTAssertEqual(s.mode, 1)
        XCTAssertEqual(s.speed, 1)   // 原始值 3 = 最大 4 - 速度 1
        XCTAssertEqual(s.brightness, 4)
        XCTAssertTrue(s.rainbow)
        XCTAssertEqual(s.color, .white)

        let original = img
        // 只关炫彩、颜色还是白：只改选项字节，白色保持 FF FF FF
        var white = s
        white.rainbow = false
        try img.setDefaultSideLight(white)
        XCTAssertEqual(img.diff(from: original), [0x27E23..<0x27E24])
        img = original

        var red = s
        red.rainbow = false
        red.color = RGB(r: 255, g: 0, b: 0)
        try img.setDefaultSideLight(red)
        XCTAssertEqual(img.raw[0x27E20..<0x27E27].map { $0 }, [0x01, 0x03, 0x04, 0x07, 0xFF, 0x00, 0x00])
        XCTAssertEqual(img.defaultSideLight, red)
        XCTAssertEqual(img.diff(from: original), [0x27E23..<0x27E24, 0x27E25..<0x27E27])
        XCTAssertTrue(img.onlyDataChanged(comparedTo: original))
    }

    func testRefusesCodePatch() throws {
        var img = try FirmwareImage(raw: synthetic())
        XCTAssertThrowsError(try img.patch(at: 0x10100, bytes: [0])) {
            XCTAssertEqual($0 as? FirmwareImage.Failure, .outsideDataRegion(offset: 0x10100))
        }
        // 跨出数据区边界也不行
        XCTAssertThrowsError(try img.patch(at: 0x28FFF, bytes: [0, 0]))
        XCTAssertNoThrow(try img.patch(at: 0x28FFF, bytes: [0]))
    }

    func testOTAPlan() throws {
        var raw = synthetic(size: 0x10000 + 300)   // 负载 300 字节 → 5 包，最后一包 44 字节、补 0
        for i in 0x10008..<raw.count { raw[i] = 1 }
        let img = try FirmwareImage(raw: raw)
        let plan = img.otaPlan
        XCTAssertEqual(img.packetCount, 5)
        XCTAssertEqual(plan.data.count, 5)
        XCTAssertTrue(plan.data.allSatisfy { $0.count == 64 })
        XCTAssertTrue(plan.data[4][..<44].allSatisfy { $0 == 1 })
        XCTAssertTrue(plan.data[4][44...].allSatisfy { $0 == 0 })
        XCTAssertEqual(Array(plan.enterBoot.prefix(8)), [0x7F, 0x55, 0xAA, 0x55, 0xAA, 0, 0, 0x82])
        XCTAssertEqual(Array(plan.start.prefix(7)), [0xBA, 0xC0, 5, 0, 0x2C, 0x01, 0])
        let sum = img.payload.reduce(0) { $0 + Int($1) }
        XCTAssertEqual(img.byteSum, UInt32(sum))
        XCTAssertEqual(Array(plan.end.prefix(10)),
                       [0xBA, 0xC2, 5, 0, UInt8(sum & 0xFF), UInt8(sum >> 8 & 0xFF), UInt8(sum >> 16 & 0xFF), 0x2C, 0x01, 0])
    }

    /// 有原厂固件文件时跟真实数值对一遍：ROYALKEY_FW=/path/634_v410.bin
    func testRealV410IfAvailable() throws {
        guard let path = ProcessInfo.processInfo.environment["ROYALKEY_FW"] else { throw XCTSkip("没设 ROYALKEY_FW") }
        let img = try FirmwareImage(fileData: Data(contentsOf: URL(fileURLWithPath: path)))
        XCTAssertEqual(img.raw.count, 184_608)
        XCTAssertEqual(img.knownName, "634_v410（原厂 4.10）")
        XCTAssertEqual(img.payload.count, 119_072)
        XCTAssertEqual(img.packetCount, 1861)
        XCTAssertEqual(img.byteSum, 0x53BA91)
        XCTAssertEqual(img.defaultSideLight?.mode, 1)
    }
}
