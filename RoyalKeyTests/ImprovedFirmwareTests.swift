import CryptoKit
import XCTest
@testable import RoyalKey

final class ImprovedFirmwareTests: XCTestCase {
    /// 仓库里的原厂固件（build_firmware.py 下载到 firmware/stock/，不进仓库）；没有就跳过要用它的测试
    private func stock(_ fw: ImprovedFirmware) throws -> FirmwareImage {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("firmware/stock/\(fw.stockName).raw")
        guard let data = try? Data(contentsOf: url) else { throw XCTSkip("没有 \(url.path)，先跑 tools/build_firmware.py") }
        return try FirmwareImage(fileData: data)
    }

    private var manifest: FirmwareManifest {
        get throws {
            let url = Bundle.main.url(forResource: "firmware-manifest", withExtension: "json")!
            return try FirmwareManifest.decode(Data(contentsOf: url))
        }
    }

    /// 内置清单 + 原厂底包合成出来的镜像，和 build_firmware.py 生成、真机刷过的完全一样
    func testBundledPatchesRebuildFlashedImages() throws {
        let m = try manifest
        for (fw, sha, packets) in [(ImprovedFirmware.yc400, "29026ec07080f30ad686a05da70e937318bb073bfbf41bb8aa88d45388b9f705", 1861),
                                   (ImprovedFirmware.yc500, "a60ff8883eb1f8e6a816ebd42cb85fe6bee87943a92a221a7975a28803d3c65c", 3397)] {
            let r = try XCTUnwrap(m.entry(fw.board)?.latest)
            XCTAssertEqual(m.entry(fw.board)?.changelog.first?.version, r.version, "最新版本要有更新日志")
            let img = try r.build(for: fw, stock: try stock(fw))
            XCTAssertEqual(img.sha256, sha)
            XCTAssertEqual(img.otaPlan.data.count, packets)
        }
    }

    /// 补丁里不能带原厂代码：每一段都是和原厂不同的字节
    func testPatchContainsOnlyChangedBytes() throws {
        let m = try manifest
        for fw in ImprovedFirmware.all {
            let s = try stock(fw).raw
            for c in try XCTUnwrap(m.entry(fw.board)?.latest.chunks) {
                let d = [UInt8](Data(base64Encoded: c.d)!)
                for (i, b) in d.enumerated() { XCTAssertNotEqual(s[c.o + i], b, String(format: "0x%X", c.o + i)) }
            }
        }
    }

    /// 防刷错：补丁拿到别的主板的原厂底包上、被篡改、越界，都拒绝
    func testPatchRejectsWrongBoardAndTampering() throws {
        let m = try manifest
        let socRelease = try XCTUnwrap(m.entry(.yc500)?.latest)
        let oldStock = try stock(.yc400), socStock = try stock(.yc500)

        XCTAssertThrowsError(try socRelease.build(for: .yc400, stock: oldStock)) {
            XCTAssertEqual($0 as? FirmwareUpdateError, .wrongBase("909_v109"))
        }
        XCTAssertThrowsError(try socRelease.build(for: .yc500, stock: oldStock)) {
            XCTAssertEqual($0 as? FirmwareUpdateError, .stockMismatch)
        }
        var tampered = socRelease
        tampered.chunks[0].d = Data([0x00, 0xBF]).base64EncodedString()
        XCTAssertThrowsError(try tampered.build(for: .yc500, stock: socStock)) {
            XCTAssertEqual($0 as? FirmwareUpdateError, .resultMismatch)
        }
        var boot = socRelease
        boot.chunks.append(.init(o: 0x100, d: Data([1]).base64EncodedString()))
        XCTAssertThrowsError(try boot.build(for: .yc500, stock: socStock))
        var outside = socRelease
        outside.chunks.append(.init(o: socStock.raw.count - 1, d: Data([1, 2]).base64EncodedString()))
        XCTAssertThrowsError(try outside.build(for: .yc500, stock: socStock))
    }

    /// 在线清单：只认信任公钥签的，内容改一个字节就不认
    func testManifestSignature() throws {
        let key = Curve25519.Signing.PrivateKey()
        let pub = key.publicKey.rawRepresentation.base64EncodedString()
        let data = try Data(contentsOf: Bundle.main.url(forResource: "firmware-manifest", withExtension: "json")!)
        let sig = Data(try key.signature(for: data).base64EncodedString().utf8)

        XCTAssertNoThrow(try FirmwareUpdates.verified(data, signature: sig, keys: [pub]))
        var bad = data
        bad[bad.count / 2] ^= 1
        XCTAssertThrowsError(try FirmwareUpdates.verified(bad, signature: sig, keys: [pub]))
        let other = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        XCTAssertThrowsError(try FirmwareUpdates.verified(data, signature: sig, keys: [other]))
        XCTAssertThrowsError(try FirmwareUpdates.verified(data, signature: sig, keys: [])) {
            XCTAssertEqual($0 as? FirmwareUpdateError, .noTrustedKey)
        }
    }

    /// 仓库里发布的在线清单（updates/firmware/）要能用驱动里写死的公钥验过；内置清单和它一致
    func testPublishedManifestIsSigned() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("updates/firmware")
        let data = try Data(contentsOf: dir.appendingPathComponent("manifest.json"))
        let sig = try Data(contentsOf: dir.appendingPathComponent("manifest.json.sig"))
        XCTAssertFalse(FirmwareUpdates.trustedKeys.isEmpty)
        XCTAssertNoThrow(try FirmwareUpdates.verified(data, signature: sig, keys: FirmwareUpdates.trustedKeys),
                         "改了 manifest.json 要重新签名：swift tools/sign_manifest.swift sign …")
        XCTAssertEqual(data, try Data(contentsOf: Bundle.main.url(forResource: "firmware-manifest", withExtension: "json")!))
    }

    /// 救砖时认主板：刷到一半的 > 最近连过的 > 只看产品 ID（要用户确认）；不认识的产品 ID 不给刷
    func testRescueIdentity() {
        let now = Date.now
        let socPending = FlashRecords.Record(board: "yc500", deviceID: 909, version: 2, date: now)
        let oldLast = FlashRecords.Record(board: "yc400", deviceID: 634, version: nil, date: now)
        XCTAssertEqual(FlashRecords.identify(bootPID: 0x4016, pending: socPending, last: oldLast), .interrupted(.yc500, socPending))
        XCTAssertEqual(FlashRecords.identify(bootPID: 0x4001, pending: socPending, last: oldLast), .remembered(.yc400, oldLast))
        XCTAssertEqual(FlashRecords.identify(bootPID: 0x4001, pending: nil, last: nil), .unverified(.yc400))
        XCTAssertTrue(FlashRecords.identify(bootPID: 0x4001, pending: nil, last: nil)!.needsConfirmation)
        XCTAssertNil(FlashRecords.identify(bootPID: 0x1234, pending: nil, last: nil))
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
