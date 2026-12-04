import XCTest
@testable import RoyalKey

@MainActor
final class BackupTests: XCTestCase {
    private func sample() -> KeyboardBackup {
        let m = KeyboardStore.layout(deviceID: 634).defaultMatrix
        return KeyboardBackup(deviceID: 634, firmware: 41013, date: Date(timeIntervalSince1970: 1_790_000_000),
                              profiles: (0..<3).map { .init(index: $0, name: "配置档 \($0 + 1)", reportRate: 1000, options: KBOptions(), matrix: m) },
                              light: LightSetting(), sideLight: LightSetting(), debounce: 5, sleep: SleepTimes())
    }

    private func roundTrip(_ b: KeyboardBackup) throws -> KeyboardBackup { try KeyboardBackup.decode(try b.encoded()) }

    private func assertRejected(_ b: KeyboardBackup, _ text: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try roundTrip(b), file: file, line: line) { e in
            XCTAssertTrue(e.localizedDescription.contains(text), "\(e.localizedDescription)", file: file, line: line)
        }
    }

    func testRoundTrip() throws {
        let b = try roundTrip(sample())
        XCTAssertEqual(b.profiles.count, 3)
        XCTAssertEqual(b.profiles[1].matrix, sample().profiles[1].matrix)
        XCTAssertEqual(b.sleep, SleepTimes())
        XCTAssertEqual(b.date, sample().date)
    }

    func testRejectsGarbage() {
        XCTAssertThrowsError(try KeyboardBackup.decode(Data("{\"hello\":1}".utf8)))
        XCTAssertThrowsError(try KeyboardBackup.decode(Data("not json".utf8)))
    }

    func testRejectsBadProfileIndex() {
        var b = sample(); b.profiles[0].index = -1
        assertRejected(b, "不存在的配置档")
        b = sample(); b.profiles[0].index = 3
        assertRejected(b, "不存在的配置档")
        b = sample(); b.profiles[1].index = 0
        assertRejected(b, "出现了两次")
    }

    func testRejectsBadValues() {
        var b = sample(); b.profiles[2].reportRate = 2000
        assertRejected(b, "回报率")
        b = sample(); b.profiles[0].matrix = Array(b.profiles[0].matrix.prefix(100))
        assertRejected(b, "键位表不完整")
        b = sample(); b.light.brightness = 9
        assertRejected(b, "主灯")
        b = sample(); b.debounce = 200
        assertRejected(b, "去抖动")
        b = sample(); b.sleep.deepWireless = 70_000
        assertRejected(b, "休眠时间")
        b = sample(); b.version = 99
        assertRejected(b, "新版驱动")
        b = sample(); b.profiles = []
        assertRejected(b, "没有任何配置档")
    }
}
