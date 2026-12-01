import Foundation
import IOKit.hid
import Observation

/// 键盘性能监控：
/// - 扫描率：固件里的扫键计数器（命令 0x3A 应答 [8..11]），每 0.5 秒读一次算差值；
/// - 回报间隔：直接读这把键盘发出的 HID 报告的时间戳。键盘只在按键变化时才发报告，
///   所以要用手掌同时压下一排键（一次产生很多连续报告），最短间隔就是 USB 轮询间隔；
/// - 按键抖动：同一个键松开后极短时间内又“按下”、或按下后极短时间内就“松开”，人手做不到，
///   通常是轴或焊点接触不良（比如轴脚歪了）。
@MainActor
@Observable
final class PerformanceMonitor {
    struct ScanSample: Identifiable {
        let id = UUID()
        let time: Date
        let hz: Double
    }

    struct Chatter: Identifiable {
        let id: UInt8          // HID 键码
        var count: Int
        var shortestMs: Double
        var last: Date
    }

    /// 最近 60 个扫描率样本（每 0.5 秒一个，共 30 秒）
    private(set) var scanSamples: [ScanSample] = []
    /// 固件是否提供扫键计数；nil = 还没读到
    private(set) var scanSupported: Bool?
    var scanHz: Double? { scanSamples.last?.hz }
    var scanAvgHz: Double? {
        let v = scanSamples.suffix(10).map(\.hz)
        return v.isEmpty ? nil : v.reduce(0, +) / Double(v.count)
    }

    /// 同一接口、同一报告 ID 的相邻报告间隔（毫秒），只留最近 600 个（滑动窗口，反映最近的情况）
    private(set) var intervals: [Double] = []
    private(set) var reportCount = 0
    /// 抖动记录，按键码
    private(set) var chatters: [UInt8: Chatter] = [:]
    private(set) var keyEvents = 0

    /// 松开后多少毫秒内又按下算抖动
    static let rebounceMs = 18.0
    /// 按下后多少毫秒内就松开算抖动
    static let blipMs = 4.0

    @ObservationIgnored private var manager: IOHIDManager?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var lastCount: (value: UInt32, time: TimeInterval)?
    @ObservationIgnored private var lastReport: [String: UInt64] = [:]
    @ObservationIgnored private var keyDown: [String: UInt64] = [:]
    @ObservationIgnored private var keyUp: [String: UInt64] = [:]
    @ObservationIgnored private weak var store: KeyboardStore?
    @ObservationIgnored private var polling = false

    private static let tick: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1_000_000   // 毫秒 / tick
    }()

    // MARK: 统计

    /// 实测最短报告间隔（去掉 0.05 ms 以下的同批报告），取第 2 百分位，避免单个异常值
    var shortestIntervalMs: Double? {
        let v = intervals.filter { $0 > 0.05 }.sorted()
        guard v.count >= 5 else { return nil }
        return v[min(v.count - 1, v.count / 50)]
    }

    /// 由最短间隔推出的 USB 轮询频率（对齐到常见档位）
    var measuredPollHz: Int? {
        guard let ms = shortestIntervalMs else { return nil }
        let steps = [8000, 4000, 2000, 1000, 500, 250, 125]
        return steps.min { abs(1000 / Double($0) - ms) < abs(1000 / Double($1) - ms) }
    }

    // MARK: 启停

    func start(store: KeyboardStore) {
        self.store = store
        guard manager == nil else { return }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let dicts = HIDMonitor.matches.map { [kIOHIDVendorIDKey: $0.vid, kIOHIDProductIDKey: $0.pid] as [String: Any] }
        IOHIDManagerSetDeviceMatchingMultiple(m, dicts as CFArray)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputReportWithTimeStampCallback(m, { ctx, _, sender, _, reportID, _, _, ts in
            let key = "\(UInt(bitPattern: sender))-\(reportID)"
            let me = Unmanaged<PerformanceMonitor>.fromOpaque(ctx!).takeUnretainedValue()
            MainActor.assumeIsolated { me.report(key: key, ts: ts) }
        }, ctx)
        IOHIDManagerRegisterInputValueCallback(m, { ctx, _, _, value in
            let el = IOHIDValueGetElement(value)
            guard IOHIDElementGetUsagePage(el) == UInt32(kHIDPage_KeyboardOrKeypad) else { return }
            let usage = IOHIDElementGetUsage(el)
            guard (0x04...0xE7).contains(usage) else { return }
            let dev = UInt(bitPattern: Unmanaged.passUnretained(IOHIDElementGetDevice(el)).toOpaque())
            let down = IOHIDValueGetIntegerValue(value) != 0
            let ts = IOHIDValueGetTimeStamp(value)
            let me = Unmanaged<PerformanceMonitor>.fromOpaque(ctx!).takeUnretainedValue()
            MainActor.assumeIsolated { me.key(UInt8(usage), down: down, dev: dev, ts: ts) }
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        manager = m

        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollScan() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        pollScan()
    }

    func stop() {
        timer?.invalidate(); timer = nil
        if let m = manager {
            IOHIDManagerRegisterInputReportWithTimeStampCallback(m, { _, _, _, _, _, _, _, _ in }, nil)   // 这个回调不能传 nil
            IOHIDManagerRegisterInputValueCallback(m, nil, nil)
            IOHIDManagerUnscheduleFromRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        manager = nil
        lastCount = nil
    }

    func resetIntervals() {
        intervals = []; lastReport = [:]
    }

    func reset() {
        intervals = []; reportCount = 0; chatters = [:]; keyEvents = 0
        lastReport = [:]; keyDown = [:]; keyUp = [:]
    }

    // MARK: 采样

    private func pollScan() {
        guard !polling, let store else { return }
        polling = true
        Task {
            defer { polling = false }
            let now = ProcessInfo.processInfo.systemUptime
            guard let c = await store.readScanCount() else {
                if store.isConnected && !store.busy { scanSupported = false }
                lastCount = nil
                return
            }
            scanSupported = true
            if let last = lastCount, now - last.time > 0.2, now - last.time < 3 {
                let d = c &- last.value
                // 开机重新从 Flash 载入配置时计数会跳；超过 10 kHz 的差值丢掉
                let hz = Double(d) / (now - last.time)
                if hz < 10_000 {
                    scanSamples.append(ScanSample(time: .now, hz: hz))
                    if scanSamples.count > 60 { scanSamples.removeFirst(scanSamples.count - 60) }
                }
            }
            lastCount = (c, now)
        }
    }

    private func report(key: String, ts: UInt64) {
        reportCount += 1
        if let last = lastReport[key], ts > last {
            let ms = Double(ts - last) * Self.tick
            if ms < 20 {      // 只看连续的报告；隔得久的是两次独立的按键
                intervals.append(ms)
                if intervals.count > 600 { intervals.removeFirst(intervals.count - 600) }
            }
        }
        lastReport[key] = ts
    }

    private func key(_ hid: UInt8, down: Bool, dev: UInt, ts: UInt64) {
        let k = "\(dev)-\(hid)"
        if down {
            keyEvents += 1
            if let up = keyUp[k], ts > up {
                let ms = Double(ts - up) * Self.tick
                if ms < Self.rebounceMs { flag(hid, ms) }
            }
            keyDown[k] = ts
        } else {
            if let dn = keyDown[k], ts > dn {
                let ms = Double(ts - dn) * Self.tick
                if ms < Self.blipMs { flag(hid, ms) }
            }
            keyUp[k] = ts
        }
    }

    private func flag(_ hid: UInt8, _ ms: Double) {
        var c = chatters[hid] ?? Chatter(id: hid, count: 0, shortestMs: ms, last: .now)
        c.count += 1
        c.shortestMs = min(c.shortestMs, ms)
        c.last = .now
        chatters[hid] = c
    }
}
