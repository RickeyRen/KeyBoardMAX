import SwiftUI
import Charts

/// 性能监控：扫描率（固件计数器）、USB 回报间隔（HID 报告时间戳）、按键抖动检测
struct PerformanceView: View {
    @Environment(KeyboardStore.self) private var store
    @State private var monitor = PerformanceMonitor()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 14)], spacing: 14) {
                    MetricCard(icon: "waveform.path.ecg", title: "扫描率", value: scanValue, detail: scanDetail,
                               tint: scanTint)
                    MetricCard(icon: "bolt.horizontal", title: "USB 回报率（实测）", value: pollValue, detail: pollDetail,
                               tint: pollTint)
                    MetricCard(icon: "slider.horizontal.3", title: "回报率设置", value: "\(store.reportRate) Hz",
                               detail: usbDetail, tint: .accentColor)
                    MetricCard(icon: "timer", title: "按键延迟（估算）", value: latencyValue, detail: latencyDetail,
                               tint: .accentColor)
                }

                if !InputMonitoring.shared.usable {
                    HStack(spacing: 12) {
                        Label("回报率实测和抖动检测要读这把键盘的原始信号，需要“输入监控”权限。扫描率不受影响。",
                              systemImage: "lock.shield")
                        Spacer(minLength: 8)
                        InputMonitoringButton(title: InputMonitoring.shared.granted ? "修复…" : "开启…").controlSize(.small)
                    }
                        .font(.callout)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                }

                HStack(alignment: .top, spacing: 18) {
                    scanChart
                    intervalChart
                }

                chatterCard
            }
            .padding(24)
        }
        .onAppear { monitor.start(store: store) }
        .onDisappear { monitor.stop() }
    }

    // MARK: 扫描率

    private var scanPeriodMs: Double? { monitor.scanAvgHz.map { 1000 / $0 } }

    private var scanValue: String {
        if let hz = monitor.scanAvgHz { return "\(Int(hz.rounded())) Hz" }
        return monitor.scanSupported == false ? "不支持" : "测量中…"
    }

    private var scanDetail: String {
        if let ms = scanPeriodMs { return String(format: "每 %.2f ms 扫一遍键盘", ms) }
        if monitor.scanSupported == false { return "固件没有扫键计数，刷带计数的固件后显示" }
        return store.isConnected ? "读取固件计数器" : "键盘未连接"
    }

    private var scanTint: Color {
        guard let hz = monitor.scanAvgHz else { return .secondary }
        return hz >= 700 ? .green : hz >= 350 ? .orange : .red
    }

    // MARK: 回报

    private var pollValue: String { monitor.measuredPollHz.map { "\($0) Hz" } ?? "待测量" }

    private var pollDetail: String {
        if let ms = monitor.shortestIntervalMs { return String(format: "最短报告间隔 %.2f ms（%d 个样本）", ms, monitor.intervals.count) }
        return "用手掌同时压下一排键再松开"
    }

    private var pollTint: Color {
        guard let hz = monitor.measuredPollHz else { return .secondary }
        return hz >= store.reportRate ? .green : .orange
    }

    private var usbDetail: String {
        switch store.usbSpeed {
        case 0: "USB 低速 1.5 Mb/s · 上限 125 Hz"
        case 1: "USB 全速 12 Mb/s · 上限 1000 Hz"
        case 2: "USB 高速 480 Mb/s · 上限 8000 Hz"
        case 3: "USB 超高速 · 上限 8000 Hz"
        default: "USB 速度未知"
        }
    }

    // MARK: 延迟

    /// 平均延迟 ≈ 半个扫描周期（按下时刻随机）+ 去抖 × 扫描周期 + 半个轮询周期
    private var latencyValue: String {
        guard let s = scanPeriodMs else { return "—" }
        let poll = 1000 / Double(monitor.measuredPollHz ?? store.reportRate)
        return String(format: "约 %.1f ms", s / 2 + Double(store.debounce) * s + poll / 2)
    }

    private var latencyDetail: String {
        guard let s = scanPeriodMs else { return "需要扫描率" }
        let poll = 1000 / Double(monitor.measuredPollHz ?? store.reportRate)
        return String(format: "最坏约 %.1f ms · 去抖 %d 次扫描", s + Double(store.debounce) * s + poll, store.debounce)
    }

    // MARK: 图表

    private var scanChart: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle("扫描率", detail: "近 30 秒")
            if monitor.scanSamples.isEmpty {
                placeholder(monitor.scanSupported == false
                            ? "这把键盘的固件没有扫键计数器。刷入带计数器的补丁固件后，这里会实时显示键盘每秒扫描多少次。"
                            : "正在读取…")
            } else {
                // 纵轴只看实际波动的范围（上下各留一点），曲线的起伏才看得出来；从 0 画起就是一条平线
                let v = monitor.scanSamples.map(\.hz)
                let lo = v.min() ?? 0, hi = v.max() ?? 1
                let pad = max(20, (hi - lo) * 0.6)
                let domain = max(0, lo - pad)...(hi + pad)
                Chart {
                    ForEach(monitor.scanSamples) { s in
                        AreaMark(x: .value("时间", s.time), yStart: .value("下限", domain.lowerBound), yEnd: .value("Hz", s.hz))
                            .interpolationMethod(.monotone)
                            .foregroundStyle(.linearGradient(colors: [Color.accentColor.opacity(0.28), Color.accentColor.opacity(0.02)],
                                                             startPoint: .top, endPoint: .bottom))
                        LineMark(x: .value("时间", s.time), y: .value("Hz", s.hz))
                            .interpolationMethod(.monotone)
                            .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round))
                    }
                    if let last = monitor.scanSamples.last {
                        PointMark(x: .value("时间", last.time), y: .value("Hz", last.hz))
                            .symbolSize(60)
                            .annotation(position: .top, alignment: .trailing, spacing: 6) {
                                Text("\(Int(last.hz.rounded())) Hz")
                                    .font(.caption.weight(.bold)).monospacedDigit()
                                    .padding(.horizontal, 7).padding(.vertical, 3)
                                    .background(Color.accentColor, in: Capsule())
                                    .foregroundStyle(.white)
                            }
                    }
                }
                .chartYScale(domain: domain)
                .chartXAxis(.hidden)
                .frame(height: 170)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
    }

    /// 报告间隔分布：USB 每隔一个轮询周期问一次，间隔会聚在轮询周期的整数倍上
    private var intervalChart: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                SectionTitle("报告间隔分布", detail: monitor.intervals.isEmpty ? nil : "最近 \(monitor.intervals.count) 个间隔")
                if !monitor.intervals.isEmpty {
                    Button("清空") { monitor.resetIntervals() }.buttonStyle(.bordered).controlSize(.small)
                }
            }
            if monitor.intervals.count < 5 {
                // 空的时候放一张示意图（虚的柱子），告诉用户测出来大概长什么样
                VStack(spacing: 12) {
                    HStack(alignment: .bottom, spacing: 10) {
                        ForEach(Array([0.85, 0.32, 0.14, 0.07, 0.04, 0.03].enumerated()), id: \.offset) { i, h in
                            VStack(spacing: 4) {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(Color.accentColor.opacity(0.10))
                                    .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.accentColor.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
                                    .frame(width: 18, height: 80 * h)
                                Text("\(i + 1)").font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .frame(height: 100, alignment: .bottom)
                    Text("用手掌同时压下一排键再松开几次。键盘连续发报告，间隔会聚在 USB 轮询周期（1000 Hz 时 1 ms）的整数倍上，最高的柱子就是 1 ms。")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, minHeight: 170)
            } else {
                // 显示占比，不显示累计次数：样本越攒越多，柱子不会一直变高
                Chart(bins, id: \.ms) { b in
                    BarMark(x: .value("间隔 (ms)", b.ms), y: .value("占比", b.share), width: .fixed(10))
                }
                .chartXScale(domain: 0...8.5)
                .chartYScale(domain: 0...100)
                .chartYAxis { AxisMarks(values: [0, 25, 50, 75, 100]) { v in
                    AxisGridLine(); AxisValueLabel { Text("\(v.as(Int.self) ?? 0)%") }
                } }
                .chartXAxis { AxisMarks(values: Array(stride(from: 0.0, through: 8, by: 1))) { v in
                    AxisGridLine(); AxisValueLabel { Text("\(v.as(Double.self).map { Int($0) } ?? 0) ms") }
                } }
                .frame(height: 170)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
    }

    /// 按 0.25 ms 分格，值是落在这一格的间隔占全部间隔的百分比
    private var bins: [(ms: Double, share: Double)] {
        var c = [Int: Int]()
        let v = monitor.intervals.filter { $0 > 0.05 && $0 <= 8.25 }
        for x in v { c[Int((x * 4).rounded()), default: 0] += 1 }
        let total = Double(max(v.count, 1))
        return c.map { (Double($0.key) / 4, Double($0.value) / total * 100) }.sorted { $0.ms < $1.ms }
    }

    // MARK: 抖动

    private var chatterCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                SectionTitle("按键抖动检测", detail: "\(monitor.keyEvents) 次按下")
                Button("清空") { monitor.reset() }.buttonStyle(.bordered).controlSize(.small)
            }
            Text(String(format: "松开后 %.0f ms 内又按下、或按下不到 %.0f ms 就松开，人手做不到，多半是轴或焊点接触不良（比如轴脚歪了）。正常打字时这里应该一直是空的。",
                        PerformanceMonitor.rebounceMs, PerformanceMonitor.blipMs))
                .font(.callout).foregroundStyle(.secondary)
            let list = monitor.chatters.values.sorted { $0.count > $1.count }
            if list.isEmpty {
                Label(monitor.keyEvents == 0 ? "随便打几个字开始检测" : "没有发现抖动", systemImage: monitor.keyEvents == 0 ? "keyboard" : "checkmark.circle.fill")
                    .foregroundStyle(monitor.keyEvents == 0 ? Color.secondary : Color.green)
            } else {
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
                    GridRow {
                        Text("按键").foregroundStyle(.secondary)
                        Text("次数").foregroundStyle(.secondary)
                        Text("最短间隔").foregroundStyle(.secondary)
                        Text("最近一次").foregroundStyle(.secondary)
                    }
                    ForEach(list) { c in
                        GridRow {
                            Text(HIDKeys.name(c.id)).font(.body.weight(.semibold))
                            Text("\(c.count)").foregroundStyle(.orange)
                            Text(String(format: "%.1f ms", c.shortestMs))
                            Text(c.last, style: .relative)
                        }
                    }
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .font(.callout).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 170, alignment: .center)
            .multilineTextAlignment(.center)
    }
}

private struct MetricCard: View {
    let icon: String
    let title: String
    let value: String
    let detail: String
    let tint: Color

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 34, height: 34)
                .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline).foregroundStyle(.secondary)
                Text(value).font(.title2.weight(.semibold)).monospacedDigit().lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 104, alignment: .topLeading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color(nsColor: .separatorColor).opacity(0.6)))
    }
}
