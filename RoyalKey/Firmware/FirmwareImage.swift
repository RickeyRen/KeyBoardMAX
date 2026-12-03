import CryptoKit
import Foundation

/// 御斧 Y98（YiChip YC3122）固件包的离线处理：解压、识别、改出厂默认值、生成升级报文。
///
/// 这里只做纯数据处理，**不碰设备**。真正往键盘发升级报文的代码刻意没有写，
/// 刷机前必须先让用户确认（见 固件调研.md 的变砖风险分析）。
struct FirmwareImage: Equatable {
    /// 解压后的完整固件（文件偏移 0 = Flash 0x01000200）
    private(set) var raw: [UInt8]

    static let flashBase: UInt32 = 0x0100_0200
    /// 升级只发这个偏移之后的部分，引导程序（0x0–0x3400）永远不会被改写
    static let appOffset = 0x10000
    static let packetSize = 64

    /// 只允许改这些区间（出厂默认配置和默认按键表），代码区一个字节都不许动
    static let dataRegions: [Range<Int>] = [0x27E00..<0x29000, 0x2C100..<0x2D100]

    /// 已知的原厂固件（解压后 SHA-256）
    static let knownImages: [String: String] = [
        "5aa44b75ada9c431fe972bcb91e8604ec04bff775dd586d923aca28ef244b6c1": "634_v410（原厂 4.10）",
        "26c7d8f1e2129bc192c57953d3fd3bf8057eaf844eaf057d67e42fec5c187c54": "909_v109（原厂 1.09）",
    ]

    enum Failure: Error, Equatable, LocalizedError {
        case decompressFailed
        case tooSmall(Int)
        case notYC3122
        case outsideDataRegion(offset: Int)
        case invalidValue(String)

        var errorDescription: String? {
            switch self {
            case .decompressFailed: "固件文件解压失败（原厂固件是 raw deflate 格式）"
            case let .tooSmall(n): "固件只有 \(n) 字节，太小了，不是完整的固件包"
            case .notYC3122: "固件里找不到引导程序和主程序的特征，可能不是 Y98 的固件"
            case let .outsideDataRegion(o): String(format: "偏移 0x%X 不在允许修改的数据区里，拒绝改代码区", o)
            case let .invalidValue(s): s
            }
        }
    }

    // MARK: - 读入

    init(raw: [UInt8]) throws {
        guard raw.count > Self.appOffset + 0x100 else { throw Failure.tooSmall(raw.count) }
        self.raw = raw
        guard Self.looksValid(raw) else { throw Failure.notYC3122 }
    }

    /// 从原厂服务器下载的文件（raw deflate）或已经解压的文件读入
    init(fileData: Data) throws {
        // 带屏幕的型号，厂商服务器上是 zip：主控固件是里面的 firmwareFile.bin（另一份 firmwareOledFile.bin 是屏幕的，不刷）
        if fileData.starts(with: [0x50, 0x4B, 0x03, 0x04]) {
            guard let bin = ZipArchive.entry("firmwareFile.bin", in: fileData) else { throw Failure.decompressFailed }
            try self.init(raw: [UInt8](bin))
            return
        }
        if let unpacked = try? (fileData as NSData).decompressed(using: .zlib) as Data, unpacked.count > Self.appOffset {
            try self.init(raw: [UInt8](unpacked))
        } else if fileData.count > Self.appOffset, Self.looksValid([UInt8](fileData)) {
            try self.init(raw: [UInt8](fileData))
        } else {
            throw Failure.decompressFailed
        }
    }

    /// YC3122 的引导程序和主程序开头都是 `ldr r0, [pc, #imm]; bx r0`，跳到本段 Flash 里的 Thumb 地址
    /// （v410：引导程序跳 0x1000401，主程序跳 0x1010401）
    private static func looksValid(_ b: [UInt8]) -> Bool {
        func entryOK(at off: Int, region: Range<UInt32>) -> Bool {
            guard b.count >= off + 4, b[off + 1] == 0x48, b[off + 2] == 0x00, b[off + 3] == 0x47 else { return false }
            let lit = off + 4 + Int(b[off]) * 4
            guard b.count >= lit + 4 else { return false }
            let target = le32(b, lit)
            return target & 1 == 1 && region.contains(target & ~1)
        }
        return entryOK(at: 0, region: flashBase..<(flashBase + 0x3400))
            && entryOK(at: appOffset, region: (flashBase + UInt32(appOffset))..<(flashBase + 0x40000))
    }

    // MARK: - 识别

    var sha256: String { SHA256.hash(data: Data(raw)).map { String(format: "%02x", $0) }.joined() }
    var knownName: String? { Self.knownImages[sha256] }

    /// 升级时真正发给键盘的部分
    var payload: ArraySlice<UInt8> { raw[Self.appOffset...] }
    var packetCount: Int { (payload.count + Self.packetSize - 1) / Self.packetSize }
    /// 升级结束包里的校验：所有字节简单相加（原厂驱动只发低 24 位）
    var byteSum: UInt32 { payload.reduce(0) { $0 &+ UInt32($1) } }

    // MARK: - 出厂默认值

    /// 侧灯出厂默认值：[模式, 速度, 亮度, 选项/炫彩, R, G, B]，v410 是 01 03 04 08 ff ff ff
    static let sideLightDefaultOffset = 0x27E20

    var defaultSideLight: LightSetting? {
        let o = Self.sideLightDefaultOffset
        guard raw.count >= o + 7 else { return nil }
        return LightSetting.decode([0x88] + raw[o..<(o + 7)])
    }

    mutating func setDefaultSideLight(_ s: LightSetting) throws {
        guard LightMode.find(s.mode) != nil || s.mode == 0 else { throw Failure.invalidValue("未知的灯效模式 \(s.mode)") }
        // 跟写设备时一样的编码（含原厂的白色映射），去掉命令字和校验
        var bytes = Array(s.encode(side: true)[1...7])
        // 原厂固件里存的是纯白 FFFFFF；FAFFFA 只是驱动写设备时的映射，这里不跟着改
        if s.mode != 0, s.color == .white { bytes.replaceSubrange(4...6, with: [0xFF, 0xFF, 0xFF]) }
        try patch(at: Self.sideLightDefaultOffset, bytes: bytes)
    }

    /// 只允许落在数据区里的修改
    mutating func patch(at offset: Int, bytes: [UInt8]) throws {
        let r = offset..<(offset + bytes.count)
        guard r.upperBound <= raw.count, Self.dataRegions.contains(where: { $0.contains(r.lowerBound) && $0.contains(r.upperBound - 1) }) else {
            throw Failure.outsideDataRegion(offset: offset)
        }
        raw.replaceSubrange(r, with: bytes)
    }

    /// 和另一个镜像比，列出不同的字节区间（用来在刷机前展示“改了什么”）
    func diff(from other: FirmwareImage) -> [Range<Int>] {
        var out: [Range<Int>] = []
        var start: Int?
        let n = max(raw.count, other.raw.count)
        for i in 0...n {
            let same = i < n && i < raw.count && i < other.raw.count && raw[i] == other.raw[i]
            let differs = i < n && !same
            if differs, start == nil { start = i }
            if !differs, let s = start { out.append(s..<i); start = nil }
        }
        return out
    }

    /// 改动是否全部在数据区里（代码区没被动过）
    func onlyDataChanged(comparedTo original: FirmwareImage) -> Bool {
        raw.count == original.raw.count && diff(from: original).allSatisfy { r in
            Self.dataRegions.contains { $0.contains(r.lowerBound) && $0.contains(r.upperBound - 1) }
        }
    }

    // MARK: - 升级报文（按原厂 YZWCommon.upgrade 生成，只生成不发送）

    struct OTAPlan {
        /// 发给正常模式键盘（PID 0x4007），让它重启进升级模式（PID 0x4001）。不带校验字节
        let enterBoot: [UInt8]
        let start: [UInt8]
        let data: [[UInt8]]
        let end: [UInt8]
    }

    var otaPlan: OTAPlan {
        let len = UInt32(payload.count)
        let n = UInt16(packetCount)
        let count = [UInt8(n & 0xFF), UInt8(n >> 8)]
        let len24 = le24(len)
        let data = stride(from: Self.appOffset, to: raw.count, by: Self.packetSize).map { off in
            let chunk = Array(raw[off..<min(off + Self.packetSize, raw.count)])
            return chunk + [UInt8](repeating: 0, count: Self.packetSize - chunk.count)
        }
        return OTAPlan(
            enterBoot: pad([0x7F, 0x55, 0xAA, 0x55, 0xAA, 0x00, 0x00, 0x82]),
            start: pad([0xBA, 0xC0] + count + len24),
            data: data,
            end: pad([0xBA, 0xC2] + count + le24(byteSum) + len24)
        )
    }

    /// 写成和原厂下载格式一样的 raw deflate 文件，方便原厂驱动也能用
    func compressedFileData() throws -> Data {
        try (Data(raw) as NSData).compressed(using: .zlib) as Data
    }
}

private func le32(_ b: [UInt8], _ o: Int) -> UInt32 {
    UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
}

private func le24(_ v: UInt32) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF)] }

private func pad(_ b: [UInt8]) -> [UInt8] { b + [UInt8](repeating: 0, count: 64 - b.count) }


/// 只读 zip：按中央目录找一个文件，支持“不压缩”和 deflate 两种。只用来解开厂商的固件包
enum ZipArchive {
    static func entry(_ name: String, in data: Data) -> Data? {
        let b = [UInt8](data)
        func u16(_ o: Int) -> Int { o + 2 <= b.count ? Int(b[o]) | Int(b[o + 1]) << 8 : -1 }
        func u32(_ o: Int) -> Int { o + 4 <= b.count ? u16(o) | u16(o + 2) << 16 : -1 }
        // 中央目录结束记录：从末尾往前找 50 4B 05 06
        guard b.count >= 22, let eocd = stride(from: b.count - 22, through: max(0, b.count - 22 - 0xFFFF), by: -1)
            .first(where: { u32($0) == 0x0605_4B50 }) else { return nil }
        var p = u32(eocd + 16)
        for _ in 0..<u16(eocd + 10) {
            guard u32(p) == 0x0201_4B50 else { return nil }
            let method = u16(p + 10), csize = u32(p + 20), usize = u32(p + 24)
            let nlen = u16(p + 28), elen = u16(p + 30), clen = u16(p + 32), local = u32(p + 42)
            guard p + 46 + nlen <= b.count else { return nil }
            if String(decoding: b[(p + 46)..<(p + 46 + nlen)], as: UTF8.self) == name {
                guard u32(local) == 0x0403_4B50 else { return nil }
                let start = local + 30 + u16(local + 26) + u16(local + 28)
                guard start >= 0, start + csize <= b.count else { return nil }
                let comp = Data(b[start..<(start + csize)])
                switch method {
                case 0: return comp
                case 8:
                    guard let out = try? (comp as NSData).decompressed(using: .zlib) as Data, out.count == usize else { return nil }
                    return out
                default: return nil
                }
            }
            p += 46 + nlen + elen + clen
        }
        return nil
    }
}
