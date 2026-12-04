import XCTest
@testable import RoyalKey

final class KeymapChunkTests: XCTestCase {
    private let base = (0..<512).map { UInt8($0 & 0x7F) }

    func testNoChangeNoChunks() {
        XCTAssertEqual(KeyboardDevice.changedChunkStarts(old: base, new: base), [])
    }

    func testSingleByteChange() {
        var new = base; new[25] ^= 0xFF          // 段 24..35
        XCTAssertEqual(KeyboardDevice.changedChunkStarts(old: base, new: new), [24])
        // 24..35 跨了 16..31 和 32..47 两次读：槽位 4 和 8
        XCTAssertEqual(KeyboardDevice.readSlots(covering: [24]), [4, 8])
    }

    func testChunkInsideOneRead() {
        var new = base; new[0] = 0xAA; new[11] = 0xBB   // 段 0..11，只在 0..15 里
        XCTAssertEqual(KeyboardDevice.changedChunkStarts(old: base, new: new), [0])
        XCTAssertEqual(KeyboardDevice.readSlots(covering: [0]), [0])
    }

    func testIdentityTagSlotAndLastChunk() {
        // 身份标记在槽位 102（字节 408..411）
        var new = base; new[408] = 0xFE; new[411] = 3
        XCTAssertEqual(KeyboardDevice.changedChunkStarts(old: base, new: new), [408])
        XCTAssertEqual(KeyboardDevice.readSlots(covering: [408]), [100, 104])
        // 最后一段 504..511 只有 8 字节，读回只读最后一次
        XCTAssertEqual(KeyboardDevice.readSlots(covering: [504]), [124])
        XCTAssertTrue(KeyboardDevice.readSlots(covering: [504]).allSatisfy { $0 * 4 + KeyboardDevice.readBytes <= KeyboardDevice.matrixBytes })
    }

    func testEveryChunkStartIsSlotAligned() {
        var new = base
        for i in new.indices { new[i] ^= 1 }
        let starts = KeyboardDevice.changedChunkStarts(old: base, new: new)
        XCTAssertEqual(starts.count, 43)   // ceil(512 / 12)
        XCTAssertTrue(starts.allSatisfy { $0 % 4 == 0 })   // 槽位号 = o / 4 必须整除
    }

    func testReceiverAliasKeepsChecksum() {
        for cmd: UInt8 in [0x3A, 0x3B, 0x3C] {
            let p = Proto.packet([cmd, 1, 2], checksum: .bit7)
            let a = KeyboardDevice.receiverAlias(p)
            XCTAssertEqual(a[0], cmd | 0x80)
            let sum = { (x: [UInt8]) in x.prefix(8).reduce(UInt8(0), &+) }
            XCTAssertEqual(sum(a), sum(p))
        }
        // 原厂命令不改
        let q = Proto.query(.getRev)
        XCTAssertEqual(KeyboardDevice.receiverAlias(q), q)
    }
}
