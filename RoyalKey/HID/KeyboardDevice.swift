import Foundation
import IOKit.hid

enum HIDError: LocalizedError {
    case sendFailed(IOReturn)
    case readFailed(IOReturn)
    case noEcho(UInt8)
    case disconnected
    case wiredOnly

    var errorDescription: String? {
        switch self {
        case let .sendFailed(r): String(format: "发送失败（IOReturn 0x%08X）", r)
        case let .readFailed(r): String(format: "读取失败（IOReturn 0x%08X）", r)
        case let .noEcho(c): String(format: "键盘没有回应命令 0x%02X", c)
        case .disconnected: "键盘已断开"
        case .wiredOnly: "2.4G 下读不全键位表（键盘经接收器每次只回 20 字节），请插上 USB 线、拨到有线再操作"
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
    private var closed = false
    private let splitReply: Bool
    /// 等应答最多多少毫秒：有线几十毫秒，接收器要走一趟无线
    private var replyTimeout: Int { splitReply ? 400 : 200 }

    init(device: IOHIDDevice, splitReply: Bool = false) {
        self.device = device
        self.splitReply = splitReply
    }

    func open() -> IOReturn { IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone)) }

    func close() {
        queue.sync {
            closed = true
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
    }

    // MARK: 底层

    /// 经接收器时 0x3A 改发 0xBA：键盘无线收到命令后只给最高位为 1 的命令回应答，增强固件 4.10.11 起把 0xBA 当 0x3A 处理。
    /// 校验和是前 7 字节之和的补数，命令码加 0x80，校验字节就减 0x80。读回的应答再把 0xBA 换回 0x3A，上层不用管。
    private static let aliasFrom: UInt8 = 0x3A, aliasTo: UInt8 = 0xBA

    private func setReport(_ packet0: [UInt8]) throws {
        guard !closed else { throw HIDError.disconnected }
        var packet = packet0
        if splitReply, packet.count > 7, packet[0] == Self.aliasFrom {
            packet[0] = Self.aliasTo
            packet[7] = packet[7] &- 0x80
        }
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
            if reply.first == Self.aliasTo { reply[0] = Self.aliasFrom }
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
    func write(_ packet: [UInt8], postDelay ms: Int = 300) throws {
        try queue.sync {
            sleepMs(10)
            try sendRetrying(packet)
            try waitReadyLocked(minDelay: ms)
        }
    }

    /// 读键位表。
    ///
    /// 键盘只保存“最后一条应答”（不是队列），而且键位页的应答没有命令回显，
    /// 读早了会拿到上一条应答。所以每页之前先发一条 GET_REV 当标记，再一直读到“和标记不一样”为止。
    /// 调用前键盘必须已就绪（write/writeMatrix 返回前会等就绪）。
    /// 页数据第 0 字节是按键类型（0/1/3/9/10），不可能是 0x80，所以不会和标记混淆。
    /// 0x2420 接收器：键盘经无线回的应答只有前 20 字节有效（2026-12-02 黑色 D98 实测：键位表一页只读到前 5 个键）。
    /// 键位表一页 64 字节，读不全；读不全再整表写回会把键位清掉，所以经它不读也不写键位表。
    func readMatrix(profile: UInt8) throws -> [UInt8] {
        guard !splitReply else { throw HIDError.wiredOnly }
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
        guard !splitReply else { throw HIDError.wiredOnly }
        try queue.sync {
            for p in Proto.matrixWritePackets(profile: profile, matrix: matrix) {
                sleepMs(10)          // 原厂每页发送前等 10ms
                try sendRetrying(p)
            }
            try waitReadyLocked(minDelay: 500)
        }
    }
}
