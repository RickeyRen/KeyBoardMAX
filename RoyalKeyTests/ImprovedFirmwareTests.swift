import XCTest
@testable import RoyalKey

final class ImprovedFirmwareTests: XCTestCase {
    /// 内置镜像能读出来、SHA-256 对得上，升级报文和 tools/flash*.py 刷真机时一样
    func testBundledImagesLoadAndMatchFlashedPacketCounts() throws {
        let old = try ImprovedFirmware.yc400.load()
        XCTAssertEqual(old.raw.count, 184_608)
        XCTAssertEqual(old.otaPlan.data.count, 1861)
        let soc = try ImprovedFirmware.yc500.load()
        XCTAssertEqual(soc.raw.count, 282_912)
        XCTAssertEqual(soc.otaPlan.data.count, 3397)        // flash-909-*.log：3397 包
        XCTAssertEqual(Array(soc.otaPlan.enterBoot.prefix(8)), [0x7F, 0x55, 0xAA, 0x55, 0xAA, 0, 0, 0x82])
        XCTAssertEqual(Array(soc.otaPlan.start.prefix(2)), [0xBA, 0xC0])
        XCTAssertEqual(Array(soc.otaPlan.end.prefix(2)), [0xBA, 0xC2])
    }

    func testBoardLookup() {
        XCTAssertEqual(ImprovedFirmware.forDevice(634)?.board, .yc400)
        XCTAssertEqual(ImprovedFirmware.forDevice(2486)?.board, .yc400)
        XCTAssertEqual(ImprovedFirmware.forDevice(909)?.board, .yc500)
        XCTAssertNil(ImprovedFirmware.forDevice(1234))
        XCTAssertEqual(ImprovedFirmware.forBootPID(0x4016)?.board, .yc500)
        XCTAssertEqual(ImprovedFirmware.forBootPID(0x4001)?.board, .yc400)
    }

    func testPatchVersionDecode() {
        var r = [UInt8](repeating: 0, count: 64)
        r[0] = 0x3A
        r[4] = ModeSourceState.sentinel                     // 原厂：哨兵原样回来
        XCTAssertNil(ModeSourceState.patchVersion(r))
        r[4] = 6                                            // 早期改进固件：第 12 字节还是请求里的 0
        XCTAssertEqual(ModeSourceState.patchVersion(r), 0)
        r[12] = 1
        XCTAssertEqual(ModeSourceState.patchVersion(r), 1)
        r[0] = 0x80
        XCTAssertNil(ModeSourceState.patchVersion(r))
    }
}
