import Foundation
import IOKit.hid

enum HIDError: LocalizedError {
    case sendFailed(IOReturn)
    case readFailed(IOReturn)
    case noEcho(UInt8)
    case disconnected
    case wiredOnly
    case chunkRejected(String)

    var errorDescription: String? {
        switch self {
        case let .sendFailed(r): String(format: "发送失败（IOReturn 0x%08X）", r)
        case let .readFailed(r): String(format: "读取失败（IOReturn 0x%08X）", r)
        case let .noEcho(c): String(format: "键盘没有回应命令 0x%02X", c)
        case .disconnected: "键盘已断开"
        case let .chunkRejected(what): "\(what)失败"
        case .wiredOnly: "2.4G 下读不全键位表（键盘经接收器每次只回 20 字节）。刷增强固件 4.10.12 后 2.4G 下也能改键；或者插上 USB 线、拨到有线再操作"
        }
    }
}

/// 键盘配置接口（UsagePage 0xFFFF / Usage 2）的收发。
/// 所有 IO 都在一个串行队列里同步执行，保证一问一答不会交错。
///
/// 经 2.4G 接收器 0x25A7:0x2420（splitReply）：命令照样写 64 字节 Feature 报告，但读的时候要读 128 字节，
/// 键盘的应答在后 64 字节（前 64 字节全 0）；应答经无线回来约要 125 ms（2026-12-01 黑色 D98 实测）。
final class KeyboardDevice: @unchecked Sendable {
    let device: IOHIDDevice
    private let queue = DispatchQueue(label: "royalkey.hid")
    /// 拔线时主线程立刻置位（不排队等正在进行的写入），队列里的重试循环下一步就会停下
    private let closedLock = NSLock()
    private var _closed = false
    private var closed: Bool { closedLock.withLock { _closed } }
    private let splitReply: Bool
    /// 等应答最多多少毫秒：有线几十毫秒，接收器要走一趟无线
    private var replyTimeout: Int { splitReply ? 400 : 200 }

    init(device: IOHIDDevice, splitReply: Bool = false) {
        self.device = device
        self.splitReply = splitReply
    }

    func open() -> IOReturn { IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone)) }

    /// 不在主线程上等队列：队列里可能正在等键盘写完 Flash（最长几秒），拔线时窗口不能跟着卡住。
    /// 先标记关闭让正在进行的操作尽快放弃，真正关设备排到队列里做
    func close() {
        closedLock.withLock { _closed = true }
        let device = device
        queue.async { IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone)) }
    }

    // MARK: 底层

    /// 经接收器时我们自己加的命令（0x3A 三模切换、0x3B / 0x3C 分段读写键位表）改发最高位为 1 的 0xBA / 0xBB / 0xBC：
    /// 键盘无线收到命令后只给最高位为 1 的命令回应答，增强固件 4.10.11（0xBA）/ 4.10.12（0xBB、0xBC）起把它们当同一条处理。
    /// 校验和是前 7 字节之和的补数，命令码加 0x80，校验字节就减 0x80。读回的应答再把最高位去掉，上层不用管。
    private static let aliased: Set<UInt8> = [0x3A, 0x3B, 0x3C]

    static func receiverAlias(_ packet0: [UInt8]) -> [UInt8] {
        var packet = packet0
        if packet.count > 7, aliased.contains(packet[0]) {
            packet[0] |= 0x80
            packet[7] = packet[7] &- 0x80
        }
        return packet
    }

    private func setReport(_ packet0: [UInt8]) throws {
        guard !closed else { throw HIDError.disconnected }
        let packet = splitReply ? Self.receiverAlias(packet0) : packet0
        let r = packet.withUnsafeBufferPointer {
            IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, 0, $0.baseAddress!, $0.count)
        }
        guard r == kIOReturnSuccess else { throw HIDError.sendFailed(r) }
    }

    private func getReport() throws -> [UInt8] {
        guard !closed else { throw HIDError.disconnected }
        let size = splitReply ? Proto.packetSize * 2 : Proto.packetSize
        var buf = [UInt8](repeating: 0, count: size)
        var len = CFIndex(buf.count)
        let r = buf.withUnsafeMutableBufferPointer {
            IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 0, $0.baseAddress!, &len)
        }
        guard r == kIOReturnSuccess else { throw HIDError.readFailed(r) }
        if splitReply {
            var reply = Array(buf[Proto.packetSize..<min(len, size)])
            if let c = reply.first, c & 0x80 != 0, Self.aliased.contains(c & 0x7F) { reply[0] = c & 0x7F }
            return reply
        }
        return Array(buf.prefix(len))
    }

    private func sleepMs(_ ms: Int) { usleep(useconds_t(ms * 1000)) }


    /// 键盘写完灯效等命令后会忙一会儿，第一次发送可能失败，所以带重试。
    private func sendRetrying(_ packet: [UInt8]) throws {
        var last: Error = HIDError.sendFailed(kIOReturnError)
        for attempt in 0..<5 {
            do { try setReport(packet); return } catch {
                last = error
                if case HIDError.disconnected = error { throw error }
                sleepMs(40 * (attempt + 1))
            }
        }
        throw last
    }

    /// 发一条查询命令，读到回显正确的回应为止（会自动丢掉上一条命令残留的回应）。
    private func queryLocked(_ packet: [UInt8]) throws -> [UInt8] {
        let cmd = packet[0]
        for _ in 0..<6 {
            try sendRetrying(packet)
            sleepMs(8)
            for _ in 0..<(replyTimeout / 25) {
                guard !closed else { throw HIDError.disconnected }
                if let resp = try? getReport(), resp.first == cmd { return resp }
                sleepMs(25)
            }
        }
        throw HIDError.noEcho(cmd)
    }

    /// 等键盘写完 Flash。
    ///
    /// 实测（2026-11-29）：写完键位后约 0.1 秒内键盘还会正常回答，随后进入约 1.6 秒的忙碌期，
    /// 期间任何查询都返回固定的假应答（00 04 00 …）。所以先等 minDelay，再要求
    /// GET_REV 连续 3 次回显正确才算就绪，最多等 timeout。
    private func waitReadyLocked(minDelay: Int, timeout: Int = 4000) throws {
        sleepMs(minDelay)
        let probe = Proto.query(.getRev)
        var ok = 0
        var waited = minDelay
        while waited < timeout {
            guard !closed else { throw HIDError.disconnected }
            if (try? setReport(probe)) != nil {
                sleepMs(20)
                var r = try? getReport()
                if splitReply {      // 接收器要等无线回来
                    var w = 20
                    while r?.first != probe[0], w < replyTimeout { sleepMs(25); w += 25; r = try? getReport() }
                    waited += w
                }
                if r?.first == probe[0] { ok += 1 } else { ok = 0 }
            } else {
                ok = 0
            }
            if ok >= 3 { return }
            sleepMs(30)
            waited += 50
        }
        throw HIDError.noEcho(probe[0])
    }

    // MARK: 对外接口（阻塞，放到后台调用）

    func query(_ packet: [UInt8]) throws -> [UInt8] {
        try queue.sync { try queryLocked(packet) }
    }

    /// 写入命令。发送过程中不读（多页写入时中途去读会让键盘配置通道卡死，2026-11-29 实测），
    /// 发完后等键盘就绪再返回，保证后面的查询读到的是真实数据。
    ///
    /// 写完至少静等 settleMs 才开始查就绪：键盘把设置存进 Flash 的那段时间里再收到命令，配置通道会卡死
    /// （之后每条命令都失败，驱动看到反复断开重连，只能拔插；原厂固件也这样，2026-11-29 就碰到过）。
    /// 2026-12-02 粉色 Y98 实测：写灯效 / 切配置档后 0.3 秒就开始每 50 ms 查一次，10 轮里会卡死 2–3 次。
    func write(_ packet: [UInt8], postDelay ms: Int = 300) throws {
        try queue.sync {
            sleepMs(10)
            try sendRetrying(packet)
            try waitReadyLocked(minDelay: max(ms, Self.settleMs))
        }
    }
    static let settleMs = 1200

    /// 读键位表。
    ///
    /// 键盘只保存“最后一条应答”（不是队列），而且键位页的应答没有命令回显，
    /// 读早了会拿到上一条应答。所以每页之前先发一条 GET_REV 当标记，再一直读到“和标记不一样”为止。
    /// 调用前键盘必须已就绪（write/writeMatrix 返回前会等就绪）。
    /// 页数据第 0 字节是按键类型（0/1/3/9/10），不可能是 0x80，所以不会和标记混淆。
    /// 0x2420 接收器：键盘经无线回的应答只有前 20 字节有效（2026-12-02 黑色 D98 实测：键位表一页只读到前 5 个键），
    /// 原厂整页读写经它都传不全。增强固件 4.10.12 起改用分段命令（chunkedKeymap），更早的固件经它不读也不写键位表。
    func readMatrix(profile: UInt8) throws -> [UInt8] {
        if splitReply || (chunkedKeymap && Self.debugChunked) {
            guard chunkedKeymap else { throw HIDError.wiredOnly }
            return try queue.sync { try readMatrixChunkedLocked(profile: profile) }
        }
        return try queue.sync {
            var out: [UInt8] = []
            for page in 0..<Proto.matrixReadPages {
                let marker = try queryLocked(Proto.query(.getRev))
                try sendRetrying(Proto.query(.getKeyMatrix, [profile, UInt8(page)]))
                var resp: [UInt8]?
                for _ in 0..<(replyTimeout / 10) {
                    sleepMs(10)
                    if let r = try? getReport(), r != marker { resp = r; break }
                }
                guard var page = resp else { throw HIDError.noEcho(Proto.Cmd.getKeyMatrix.rawValue) }
                if page.count < Proto.packetSize { page += [UInt8](repeating: 0, count: Proto.packetSize - page.count) }
                out += page.prefix(Proto.packetSize)
            }
            return out
        }
    }

    /// 只发不等（进刷机模式的命令：键盘收到后马上重启，不会再应答）
    func sendOnly(_ packet: [UInt8]) throws {
        try queue.sync { try setReport(packet) }
    }

    func writeMatrix(profile: UInt8, matrix: [UInt8]) throws {
        if splitReply || (chunkedKeymap && Self.debugChunked) {
            guard chunkedKeymap else { throw HIDError.wiredOnly }
            return try queue.sync { try writeMatrixChunkedLocked(profile: profile, matrix: matrix) }
        }
        try queue.sync {
            for p in Proto.matrixWritePackets(profile: profile, matrix: matrix) {
                sleepMs(10)          // 原厂每页发送前等 10ms
                try sendRetrying(p)
            }
            // 发完 9 页先静等 2.2 秒再查询：键盘还在一页页处理时插进 GET_REV，配置通道会卡死（之后每条命令都失败、
            // 驱动看到的是反复断开重连，只能拔插恢复）。2026-12-02 粉色 Y98 4.10.13 实测：写完马上每 50 ms 查一次，
            // 12 次里第 3 次就卡死；静等 2.2 秒再查 12/12 正常。原来等 0.5 秒就开始查。
            try waitReadyLocked(minDelay: 2200, timeout: 6000)
        }
    }

    // MARK: 分段读写键位表（增强固件 4.10.12，经 2.4G 接收器用）
    //
    // 0x3B 读：[1]=配置档 [2]=槽位（4 字节一个）→ 应答 [1][2] 回显、[3]=状态、[4..19]=16 字节
    // 0x3C 写：[1]=0 装入（Flash → 写入缓冲区）/ 1 改（[2]=槽位 [3]=字节数 ≤12，数据在 [8..]）/ 2 提交（[2]=配置档，必须是激活档）
    //   应答 [3]=状态、[4]=键盘无线收到的命令包长度、[8..19] 回显
    // 见 tools/patch_keychunk.py。

    /// 键盘是 4.10.12 以上的增强固件：经接收器可以分段读写键位表（KeyboardStore 读到版本后设置）
    var chunkedKeymap = false
    /// 调试：-debugStatusFile 时把设备层的异常也记进去
    static func debugNote(_ msg: String) {
        guard let path = UserDefaults.standard.string(forKey: "debugStatusFile"), let h = FileHandle(forWritingAtPath: path) else { return }
        h.seekToEndOfFile(); h.write(Data("\(Date()) device \(msg)\n".utf8)); try? h.close()
    }
    /// 调试：-debugChunkedKeymap YES 时有线也走分段读写（不用拨 2.4G 就能在真机上测分段命令）
    private static let debugChunked = UserDefaults.standard.bool(forKey: "debugChunkedKeymap")
    /// 每个配置档最后一次读到 / 写进的键位表：写的时候只发变了的段
    private var matrixCache: [UInt8: [UInt8]] = [:]
    private static let chunkRead: UInt8 = 0x3B, chunkWrite: UInt8 = 0x3C
    static let readBytes = 16, putBytes = 12, matrixBytes = 512

    /// 要改写的段（每段 putBytes 字节）的起始字节偏移：只发和键盘里不一样的段
    static func changedChunkStarts(old: [UInt8], new: [UInt8]) -> [Int] {
        stride(from: 0, to: matrixBytes, by: putBytes).filter { o in
            new[o ..< min(o + putBytes, matrixBytes)] != old[o ..< min(o + putBytes, matrixBytes)]
        }
    }

    /// 读回核对这些段要读哪些槽位（0x3B 一次读 16 字节 = 4 个槽位；一段 12 字节可能跨两次读）
    static func readSlots(covering starts: [Int]) -> [Int] {
        Set(starts.flatMap { o in [o / readBytes * 4, (min(o + putBytes, matrixBytes) - 1) / readBytes * 4] }).sorted()
    }

    /// 发一条分段命令，等到命令码和 [1][2] 都对得上的应答（经无线可能读到上一条的应答）
    private func chunkQueryLocked(_ body: [UInt8]) throws -> [UInt8] {
        let packet = Proto.packet(body, checksum: .bit7)
        for _ in 0..<4 {
            try sendRetrying(packet)
            sleepMs(8)
            for _ in 0..<(replyTimeout / 25) {
                if var r = try? getReport(), r.count >= 20, r[0] == body[0], r[1] == body[1], r[2] == body[2] {
                    // 接收器把无线包拷进缓冲区时头先到、尾巴还是上一包的（2026-12-02 实测约 1% 的应答这样，
                    // 读错过槽位 102–103 / 58–59 / 27，显示成禁用、身份标记丢失）：
                    // 隔一会儿再读，前 20 字节两次一样才算数
                    for _ in 0..<6 {
                        sleepMs(30)
                        guard let again = try? getReport(), again.count >= 20 else { continue }
                        if again.prefix(20) == r.prefix(20) { return r }
                        Self.debugNote("reply changed: \(r.prefix(20).map { String(format: "%02x", $0) }.joined()) -> \(again.prefix(20).map { String(format: "%02x", $0) }.joined())")
                        r = again
                    }
                    break
                }
                sleepMs(25)
            }
        }
        throw HIDError.noEcho(body[0])
    }

    private func readChunkLocked(profile: UInt8, slot: Int) throws -> [UInt8] {
        let r = try chunkQueryLocked([Self.chunkRead, profile, UInt8(slot)])
        guard r[3] == 0 else { throw HIDError.chunkRejected("读键位表") }
        return Array(r[4 ..< 4 + Self.readBytes])
    }

    private func readMatrixChunkedLocked(profile: UInt8) throws -> [UInt8] {
        var out: [UInt8] = []
        for slot in stride(from: 0, to: Self.matrixBytes / 4, by: Self.readBytes / 4) {
            out += try readChunkLocked(profile: profile, slot: slot)
        }
        matrixCache[profile] = out
        return out
    }

    /// 装入 Flash 里的键位表 → 只改变了的段 → 提交（键盘写 Flash 后忙一阵）→ 读回变了的段核对。
    /// 每段改完都核对回显：经无线收到的命令包要是被截短，回显就和发的不一样，不提交，Flash 不动。
    private func writeMatrixChunkedLocked(profile: UInt8, matrix: [UInt8]) throws {
        var new = matrix + [UInt8](repeating: 0, count: max(0, Self.matrixBytes - matrix.count))
        var old = try matrixCache[profile] ?? readMatrixChunkedLocked(profile: profile)
        // 原厂整页写只写前 504 字节，最后两个槽位保持键盘里原来的值
        new.replaceSubrange(504 ..< Self.matrixBytes, with: old[504 ..< Self.matrixBytes])
        func changedStarts() -> [Int] { Self.changedChunkStarts(old: old, new: new) }
        func readSlots(_ starts: [Int]) -> [Int] { Self.readSlots(covering: starts) }
        var starts = changedStarts()
        guard !starts.isEmpty else { return }
        // 保险：要改的段先现读一遍：用户没动的字节以键盘里的实际内容为准，免得把读错的字节一起写进去。
        for slot in readSlots(starts) {
            let fresh = try readChunkLocked(profile: profile, slot: slot)
            for (i, b) in fresh.enumerated() where slot * 4 + i < 504 {
                let k = slot * 4 + i
                if new[k] == old[k] { new[k] = b }
                old[k] = b
            }
        }
        starts = changedStarts()
        guard !starts.isEmpty else { matrixCache[profile] = old; return }
        var r = try chunkQueryLocked([Self.chunkWrite, 0, profile])
        guard r[3] == 0 else { throw HIDError.chunkRejected("装入键位表") }
        for o in starts {
            let n = min(Self.putBytes, Self.matrixBytes - o)
            let data = Array(new[o ..< o + n])
            r = try chunkQueryLocked([Self.chunkWrite, 1, UInt8(o / 4), UInt8(n), 0, 0, 0, 0] + data)
            guard r[3] == 0, Array(r[8 ..< 8 + n]) == data else {
                throw HIDError.chunkRejected("改键位表（键盘收到的数据不完整，命令包长度 \(r[4])）")
            }
        }
        r = try chunkQueryLocked([Self.chunkWrite, 2, profile])
        guard r[3] == 0 else { throw HIDError.chunkRejected("保存键位表（只能写当前激活的配置档）") }
        matrixCache[profile] = nil
        try waitReadyLocked(minDelay: 500)
        // 读回变了的段核对
        var back = old
        for slot in readSlots(starts) {
            back.replaceSubrange(slot * 4 ..< slot * 4 + Self.readBytes, with: try readChunkLocked(profile: profile, slot: slot))
        }
        let changed = starts.flatMap { o in o ..< min(o + Self.putBytes, Self.matrixBytes) }
        guard changed.allSatisfy({ back[$0] == new[$0] }) else { throw HIDError.chunkRejected("核对键位表（读回的和写进去的不一样）") }
        matrixCache[profile] = new
    }
}
