import Foundation
import IOKit.hid

enum HIDError: LocalizedError {
    case sendFailed(IOReturn)
    case readFailed(IOReturn)
    case noEcho(UInt8)
    case disconnected

    var errorDescription: String? {
        switch self {
        case let .sendFailed(r): String(format: "发送失败（IOReturn 0x%08X）", r)
        case let .readFailed(r): String(format: "读取失败（IOReturn 0x%08X）", r)
        case let .noEcho(c): String(format: "键盘没有回应命令 0x%02X", c)
        case .disconnected: "键盘已断开"
        }
    }
}

/// 键盘配置接口（UsagePage 0xFFFF / Usage 2）的收发。
/// 所有 IO 都在一个串行队列里同步执行，保证一问一答不会交错。
final class KeyboardDevice: @unchecked Sendable {
    let device: IOHIDDevice
    private let queue = DispatchQueue(label: "royalkey.hid")
    private var closed = false

    init(device: IOHIDDevice) {
        self.device = device
    }

    func open() -> IOReturn { IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone)) }

    func close() {
        queue.sync {
            closed = true
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
    }

    // MARK: 底层

    private func setReport(_ packet: [UInt8]) throws {
        guard !closed else { throw HIDError.disconnected }
        let r = packet.withUnsafeBufferPointer {
            IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, 0, $0.baseAddress!, $0.count)
        }
        guard r == kIOReturnSuccess else { throw HIDError.sendFailed(r) }
    }

    private func getReport() throws -> [UInt8] {
        guard !closed else { throw HIDError.disconnected }
        var buf = [UInt8](repeating: 0, count: Proto.packetSize)
        var len = CFIndex(buf.count)
        let r = buf.withUnsafeMutableBufferPointer {
            IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 0, $0.baseAddress!, &len)
        }
        guard r == kIOReturnSuccess else { throw HIDError.readFailed(r) }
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
        for _ in 0..<4 {
            try sendRetrying(packet)
            sleepMs(8)
            for _ in 0..<4 {
                if let resp = try? getReport(), resp.first == cmd { return resp }
                sleepMs(25)
            }
        }
        throw HIDError.noEcho(cmd)
    }

    // MARK: 对外接口（阻塞，放到后台调用）

    func query(_ packet: [UInt8]) throws -> [UInt8] {
        try queue.sync { try queryLocked(packet) }
    }

    /// 写入命令。postDelay 之后读一次把键盘的应答取走，避免干扰下一条查询。
    func write(_ packet: [UInt8], postDelay ms: Int = 30) throws {
        try queue.sync {
            try sendRetrying(packet)
            sleepMs(ms)
            _ = try? getReport()
        }
    }

    /// 读键位表。这条命令的回应没有回显，先用一条查询把收发对齐。
    func readMatrix(profile: UInt8) throws -> [UInt8] {
        try queue.sync {
            _ = try queryLocked(Proto.query(.getRev))
            var out: [UInt8] = []
            for page in 0..<Proto.matrixReadPages {
                try sendRetrying(Proto.query(.getKeyMatrix, [profile, UInt8(page)]))
                sleepMs(10)
                var resp = try getReport()
                if resp.count < Proto.packetSize { resp += [UInt8](repeating: 0, count: Proto.packetSize - resp.count) }
                out += resp.prefix(Proto.packetSize)
            }
            return out
        }
    }

    func writeMatrix(profile: UInt8, matrix: [UInt8]) throws {
        try queue.sync {
            for p in Proto.matrixWritePackets(profile: profile, matrix: matrix) {
                try sendRetrying(p)
                sleepMs(15)
                _ = try? getReport()
            }
            // 原厂驱动在 macOS 上写完键位等 1 秒
            sleepMs(1000)
        }
    }
}
