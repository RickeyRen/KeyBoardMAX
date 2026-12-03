import XCTest
@testable import RoyalKey

final class ExperimentalFirmwareTests: XCTestCase {
    private let catalog = ExperimentalCatalog.bundled

    /// firmware/stock/ 里的原厂固件（tools/build_experimental.py 下载，不进仓库）；没有就跳过
    private func stock(_ m: ExperimentalModel) throws -> FirmwareImage {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("firmware/stock/\(m.stock).raw")
        guard let data = try? Data(contentsOf: url) else { throw XCTSkip("没有 \(url.path)，先跑 tools/build_experimental.py") }
        return try FirmwareImage(fileData: data)
    }

    @MainActor
    func testCatalog() {
        let y98 = KeyboardStore.knownDeviceIDs
        XCTAssertEqual(catalog.models.count, 16)
        XCTAssertEqual(Set(catalog.models.map(\.devID)).count, catalog.models.count, "设备号不能重复")
        for m in catalog.models {
            XCTAssertFalse(y98.contains(m.devID), "\(m.name) 不能和御斧 Y98 的设备号重叠")
            XCTAssertEqual(m.appPID, 0x4015)
            XCTAssertEqual(m.bootPID, 0x4016)
            XCTAssertNotNil(m.full.version)
            XCTAssertFalse(m.rescue.chunks.isEmpty)
            XCTAssertTrue((m.rescue.chunks + m.full.chunks).allSatisfy { $0.o >= FirmwareImage.appOffset }, "补丁不许碰引导程序")
        }
        XCTAssertEqual(catalog.model(deviceID: 1812)?.name, "ikbc 3MRGB-207")
        XCTAssertEqual(catalog.model(deviceID: 1812)?.stockVersionText, "1.08")
        XCTAssertEqual(catalog.model(deviceID: 768)?.stockVersionText, "1.10")
        XCTAssertNil(catalog.model(deviceID: 909))
    }

    /// 补丁打在原厂固件上，合成出来的就是仿真验证过的那份；补丁里只有改过的字节；拿错底包、被篡改都拒绝
    func testPatchesRebuildEmulatedImages() throws {
        var checked = 0
        for m in catalog.models {
            guard let s = try? stock(m) else { continue }
            XCTAssertEqual(try m.image(.stock, stock: s).sha256, m.stockSHA256)
            for stage in [ExperimentalModel.Stage.rescue, .full] {
                let img = try m.image(stage, stock: s)
                XCTAssertEqual(img.sha256, stage == .rescue ? m.rescue.resultSHA256 : m.full.resultSHA256)
                XCTAssertEqual(Array(img.raw[..<FirmwareImage.appOffset]), Array(s.raw[..<FirmwareImage.appOffset]), "引导区不变")
                for c in stage == .rescue ? m.rescue.chunks : m.full.chunks {
                    for (i, b) in Data(base64Encoded: c.d)!.enumerated() { XCTAssertNotEqual(s.raw[c.o + i], b) }
                }
            }
            var tampered = m
            tampered.full.chunks[0].d = Data([0x00, 0xBF]).base64EncodedString()
            XCTAssertThrowsError(try tampered.image(.full, stock: s)) { XCTAssertEqual($0 as? FirmwareUpdateError, .resultMismatch) }
            if let other = catalog.models.first(where: { $0.devID != m.devID }) {
                XCTAssertThrowsError(try other.image(.full, stock: s)) { XCTAssertEqual($0 as? FirmwareUpdateError, .stockMismatch) }
            }
            checked += 1
        }
        if checked == 0 { throw XCTSkip("firmware/stock/ 里没有社区测试型号的原厂固件") }
    }

    /// 厂商服务器上带屏幕的型号是 zip：取里面的 firmwareFile.bin（deflate 或不压缩都行）
    func testZipFirmwarePackage() throws {
        var raw = [UInt8](repeating: 0, count: 0x12000)
        // 引导程序和主程序入口：ldr r0,[pc,#0] ; bx r0 ; .word 目标
        raw.replaceSubrange(0..<8, with: [0x00, 0x48, 0x00, 0x47, 0x01, 0x04, 0x00, 0x01])
        raw.replaceSubrange(0x10000..<0x10008, with: [0x00, 0x48, 0x00, 0x47, 0x01, 0x04, 0x01, 0x01])
        for k in 0x10100..<0x11000 { raw[k] = UInt8(k * 7 & 0xFF) }
        let deflated = try (Data(raw) as NSData).compressed(using: .zlib) as Data
        for (method, body) in [(UInt16(8), deflated), (0, Data(raw))] {
            let zip = Self.zip([("firmwareOledFile.bin", 0, Data([1, 2, 3]), 3), ("firmwareFile.bin", method, body, raw.count)])
            let img = try FirmwareImage(fileData: zip)
            XCTAssertEqual(img.raw, raw)
        }
        XCTAssertThrowsError(try FirmwareImage(fileData: Self.zip([("other.bin", 0, Data(raw), raw.count)])))
    }

    /// 别家键盘停在刷机模式（产品 ID 和 SoC 版 Y98 一样）：Y98 的救砖不认，社区测试页认
    func testRescueIdentityForExperimentalBoards() throws {
        let m = try XCTUnwrap(catalog.model(deviceID: 1812))
        let now = Date.now
        let expPending = FlashRecords.Record(board: FlashRecords.experimentalBoard(1812), deviceID: 1812, version: 1, date: now)
        let expLast = FlashRecords.Record(board: FlashRecords.experimentalBoard(1812), deviceID: 1812, version: nil, date: now)
        let y98Last = FlashRecords.Record(board: "yc500", deviceID: 909, version: nil, date: now)

        XCTAssertNil(FlashRecords.identify(bootPID: 0x4016, pending: expPending, last: y98Last))
        XCTAssertNil(FlashRecords.identify(bootPID: 0x4016, pending: nil, last: expLast))
        XCTAssertEqual(FlashRecords.experimentalIdentity(bootPID: 0x4016, pending: expPending, last: y98Last)?.model, m)
        XCTAssertEqual(FlashRecords.experimentalIdentity(bootPID: 0x4016, pending: expPending, last: y98Last)?.interrupted, true)
        XCTAssertEqual(FlashRecords.experimentalIdentity(bootPID: 0x4016, pending: nil, last: expLast)?.interrupted, false)
        // Y98 刷到一半、或者最近连的是 Y98：社区测试页不认
        let y98Pending = FlashRecords.Record(board: "yc500", deviceID: 909, version: 2, date: now)
        XCTAssertNil(FlashRecords.experimentalIdentity(bootPID: 0x4016, pending: y98Pending, last: expLast))
        XCTAssertNil(FlashRecords.experimentalIdentity(bootPID: 0x4016, pending: nil, last: y98Last))
        XCTAssertNil(FlashRecords.experimentalIdentity(bootPID: 0x4001, pending: expPending, last: nil))
        XCTAssertEqual(FlashRecords.identify(bootPID: 0x4016, pending: y98Pending, last: expLast), .interrupted(.yc500, y98Pending))
    }

    func testStagesAndReport() throws {
        let m = try XCTUnwrap(catalog.model(deviceID: 2656))
        var r = CommunityTestRecord(devID: m.devID)
        XCTAssertEqual(r.nextStage, 1)
        r.stockFlashed = .now
        XCTAssertEqual(r.nextStage, 2)
        r.rescueEntered = .now
        XCTAssertEqual(r.nextStage, 3)
        r.fullFlashed = .now
        r.scanHz = 998.6
        XCTAssertEqual(r.nextStage, 4)
        r.problems = ["第一次按住 Esc 没进去"]
        let text = CommunityTests.report(m, r, driver: "0.2.0（build 2）", os: "macOS")
        XCTAssertTrue(text.contains("ABKO AO98"))
        XCTAssertTrue(text.contains("| 设备号 | 2656 |"))
        XCTAssertTrue(text.contains("999 Hz"))
        XCTAssertTrue(text.contains("第一次按住 Esc 没进去"))
        let url = try XCTUnwrap(CommunityTests.issueURL(text))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(url.host, "github.com")
        XCTAssertEqual(items.first { $0.name == "title" }?.value, "社区测试报告：ABKO AO98")
        XCTAssertEqual(items.first { $0.name == "body" }?.value, text)
        XCTAssertLessThan(url.absoluteString.count, 8000, "GitHub 的 URL 长度有上限")
    }

    /// 拼一个最简单的 zip（本地文件头 + 中央目录 + 结束记录）
    private static func zip(_ files: [(name: String, method: UInt16, body: Data, size: Int)]) -> Data {
        var out = Data(), central = Data()
        func u16(_ v: Int) -> Data { withUnsafeBytes(of: UInt16(v).littleEndian) { Data($0) } }
        func u32(_ v: Int) -> Data { withUnsafeBytes(of: UInt32(v).littleEndian) { Data($0) } }
        for f in files {
            let name = Data(f.name.utf8), offset = out.count, method = Int(f.method)
            var local = u32(0x0403_4B50)
            local += u16(20); local += u16(0x800); local += u16(method); local += u16(0); local += u16(0); local += u32(0)
            local += u32(f.body.count); local += u32(f.size); local += u16(name.count); local += u16(0)
            out += local; out += name; out += f.body
            var c = u32(0x0201_4B50)
            c += u16(20); c += u16(20); c += u16(0x800); c += u16(method); c += u16(0); c += u16(0); c += u32(0)
            c += u32(f.body.count); c += u32(f.size); c += u16(name.count); c += u16(0); c += u16(0); c += u16(0); c += u16(0)
            c += u32(0); c += u32(offset)
            central += c; central += name
        }
        let cdStart = out.count
        out += central
        var end = u32(0x0605_4B50)
        end += u16(0); end += u16(0); end += u16(files.count); end += u16(files.count)
        end += u32(central.count); end += u32(cdStart); end += u16(0)
        out += end
        return out
    }
}
