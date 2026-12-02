import XCTest
@testable import RoyalKey

final class LayoutTests: XCTestCase {
    /// 2026-12-02 从黄色 Y98（909，SoC 版）出厂的配置档 1 读到的键位表
    static let soc909Factory: [UInt8] = [0,0,41,0,0,0,53,0,0,0,43,0,0,0,57,0,0,0,225,0,0,0,224,0,0,0,58,0,0,0,30,0,0,0,20,0,0,0,4,0,0,0,100,0,0,0,0,0,0,0,59,0,0,0,31,0,0,0,26,0,0,0,22,0,0,0,29,0,0,0,227,0,0,0,60,0,0,0,32,0,0,0,8,0,0,0,7,0,0,0,27,0,0,0,226,0,0,0,61,0,0,0,33,0,0,0,21,0,0,0,9,0,0,0,6,0,0,0,0,0,0,0,62,0,0,0,34,0,0,0,23,0,0,0,10,0,0,0,25,0,0,0,0,0,0,0,63,0,0,0,35,0,0,0,28,0,0,0,11,0,0,0,5,0,0,0,44,0,0,0,64,0,0,0,36,0,0,0,24,0,0,0,13,0,0,0,17,0,0,0,0,0,0,0,65,0,0,0,37,0,0,0,12,0,0,0,14,0,0,0,16,0,0,0,0,0,0,0,66,0,0,0,38,0,0,0,18,0,0,0,15,0,0,0,54,0,0,0,230,0,0,0,67,0,0,0,39,0,0,0,19,0,0,0,51,0,0,0,55,0,10,1,0,0,0,0,68,0,0,0,45,0,0,0,47,0,0,0,52,0,0,0,56,0,0,0,228,0,0,0,69,0,0,0,46,0,0,0,48,0,0,0,50,0,0,0,229,0,0,0,80,0,0,0,75,0,0,0,42,0,0,0,49,0,0,0,40,0,0,0,82,0,0,0,81,0,0,0,78,0,0,0,83,0,0,0,95,0,0,0,92,0,0,0,89,0,0,0,79,0,0,0,76,0,0,0,84,0,0,0,96,0,0,0,93,0,0,0,90,0,0,0,98,0,0,0,73,0,0,0,85,0,0,0,97,0,0,0,94,0,0,0,91,0,0,0,99,0,0,0,0,0,0,0,86,0,0,0,87,0,0,0,0,0,0,0,88,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0]

    func testSoCDefaultMatchesFactory() {
        XCTAssertEqual(KeyboardLayout.y98SoC.defaultMatrix, Self.soc909Factory)
    }

    func testBottomRowSlots() {
        let old = KeyboardLayout.y98, soc = KeyboardLayout.y98SoC
        func slot(_ l: KeyboardLayout, _ hid: UInt8) -> Int? { l.slot(for: l.keys.first { $0.hid == hid }!) }
        XCTAssertEqual(slot(old, 0x50), 83); XCTAssertEqual(slot(soc, 0x50), 77)   // ←
        XCTAssertEqual(slot(old, 0x63), 107); XCTAssertEqual(slot(soc, 0x63), 101) // 小键盘 .
        XCTAssertEqual(slot(old, 0x04), slot(soc, 0x04))                            // A 不变
    }

    func testConvertBetweenBoards() {
        let old = KeyboardLayout.y98, soc = KeyboardLayout.y98SoC
        XCTAssertEqual(old.convert(old.defaultMatrix, to: soc), soc.defaultMatrix)
        XCTAssertEqual(soc.convert(soc.defaultMatrix, to: old), old.defaultMatrix)
        // 老版上把 ← 改成 B，搬到 SoC 版后还是 ← 那个键是 B
        var m = old.defaultMatrix
        m.replaceSubrange(83 * 4 ..< 84 * 4, with: [0, 0, 0x05, 0])
        let c = old.convert(m, to: soc)
        XCTAssertEqual(Array(c[77 * 4 ..< 78 * 4]), [0, 0, 0x05, 0])
        XCTAssertEqual(Array(c[83 * 4 ..< 84 * 4]), [0, 0, 0x51, 0])
    }
}
