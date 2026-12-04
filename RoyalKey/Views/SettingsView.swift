import SwiftUI

struct SettingsView: View {
    @Environment(KeyboardStore.self) private var store
    @State private var confirmReset = false
    @Environment(Router.self) private var router

    var body: some View {
        Form {
            Section {
                optionToggle("Mac 模式", "把 Alt/Win 当作 Option/Command", \.macMode)
                optionToggle("锁定 Win 键", "打游戏时防误触", \.winLock)
                optionToggle("WASD 和方向键互换", "按 W/A/S/D 输出方向键，反之亦然", \.wasdArrowSwap)
            } header: {
                SettingsHeader("按键", icon: "command", tint: .blue)
            } footer: {
                Text("这几项按配置档分别保存。")
            }

            Section {
                Picker("回报率", selection: Binding(
                    get: { store.reportRate },
                    set: { hz in Task { await store.applyReportRate(hz) } }
                )) {
                    ForEach(Proto.reportRates, id: \.hz) { Text("\($0.hz) Hz").tag($0.hz) }
                }
                Stepper(value: Binding(
                    get: { Int(store.debounce) },
                    set: { v in Task { await store.applyDebounce(UInt8(v)) } }
                ), in: 1...10) {
                    // 固件按“连续几次扫描都一样才认”去抖，扫描间隔看主板和固件（store.scanMs）；设成 0 会触发固件计数器回绕，按键要延迟约 0.6 秒才生效
                    LabeledContent("去抖动", value: "\(store.debounce) 次扫描（约 \(String(format: "%.1f", store.debounceMs)) ms）")
                }
            } header: {
                SettingsHeader("性能", icon: "gauge.with.dots.needle.67percent", tint: .orange)
            } footer: {
                Text("回报率越高延迟越低（1000 Hz ≈ 1 ms）。这把键盘约每 \(String(format: "%.2g", store.scanMs)) ms 扫描一次按键，去抖每加 1 就多约 \(String(format: "%.2g", store.scanMs)) ms 延迟；越小越灵敏，但按键老化后可能出现连击，可以在“按键测试”里检查。")
            }

            if let ms = store.modeSource {
                Section {
                    Picker("切换方式", selection: Binding(
                        get: { ms.source },
                        set: { v in Task { await store.applyModeSource(v) } }
                    )) {
                        ForEach(ModeSource.allCases) { Text($0.title).tag($0) }
                    }
                    LabeledContent("当前模式", value: ms.currentName(soc: store.isSoC))
                } header: {
                    SettingsHeader("连接模式", icon: "arrow.triangle.swap", tint: .green)
                } footer: {
                    Text(Self.modeSourceFooter(ms.source))
                }
            }

            Section {
                SleepRow(title: "浅睡眠", seconds: store.sleep.wireless, range: 0...60, allowsNever: true) { m in
                    var s = store.sleep; s.wireless = m; s.bluetooth = m
                    Task { await store.applySleep(s) }
                }
                SleepRow(title: "深睡眠", seconds: store.sleep.deepWireless, range: 10...60, allowsNever: false) { m in
                    var s = store.sleep; s.deepWireless = m; s.deepBluetooth = m
                    Task { await store.applySleep(s) }
                }
            } header: {
                SettingsHeader("无线休眠", icon: "moon.zzz.fill", tint: .indigo)
            } footer: {
                Text("只影响 2.4G 和蓝牙模式，蓝牙和 2.4G 设成一样。")
            }

            Section {
                Button("恢复出厂设置…", role: .destructive) { confirmReset = true }
            } header: {
                SettingsHeader("重置", icon: "arrow.counterclockwise", tint: .red)
            } footer: {
                Text("会清掉所有配置档里的改键、宏和灯效。建议先用工具栏的“备份”保存一份。")
            }

            Section {
                LabeledContent("驱动版本", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
                LabeledContent("键盘固件", value: store.firmware.map { String(format: "%X.%02X", $0 >> 8, $0 & 0xFF) } ?? "—")
                LabeledContent("通信方式", value: "USB HID Feature 报告，不需要后台进程")
                LabeledContent {
                    HStack(spacing: 10) {
                        let im = InputMonitoring.shared
                        Text(im.usable ? "已开启" : im.granted ? "已开启，未生效" : "未开启")
                            .foregroundStyle(im.usable ? .green : im.granted ? .orange : .secondary)
                        if !im.usable { InputMonitoringButton(title: im.granted ? "修复…" : "开启…").controlSize(.small) }
                    }
                } label: {
                    Text("输入监控")
                    Text("按键测试测 Fn、F11 和性能页实测回报率要用；其余功能不需要").font(.caption)
                }
            } header: {
                SettingsHeader("关于", icon: "info", tint: .gray)
            } footer: {
                Text("KeyBoardMAX 是 ROYALAXE（御斧）Y98 / D98 的第三方 Mac 驱动，协议来自原厂驱动解包并经过真机验证。")
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity)
        .disabled(store.busy)
        .confirmationDialog("确定要恢复出厂设置吗？", isPresented: $confirmReset) {
            Button("先备份…") {
                Task { if let b = await store.makeBackup() { router.exporting = BackupDocument(backup: b) } }
            }
            Button("恢复出厂设置", role: .destructive) { Task { await store.factoryReset() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("所有配置档的改键、宏、灯光都会清除，无法撤销。建议先备份一份；配置档名字只存在这台 Mac 上，不受影响。")
        }
    }

    private static func modeSourceFooter(_ s: ModeSource) -> String {
        let keys = "快捷键：Fn + 小键盘 / 有线，Fn + * 2.4G，Fn + - 蓝牙（沿用上次的蓝牙通道）。"
        switch s {
        case .both: return keys + "拨动右上角三模开关时以开关为准，之后按快捷键可以随时改。"
        case .switchOnly: return "和原厂一样只看右上角三模开关，快捷键不起作用。"
        case .hotkeyOnly: return keys + "三模开关被忽略，适合开关坏掉的键盘。设置保存在键盘里，换电脑也有效。"
        }
    }

    private func optionToggle(_ title: String, _ detail: String?, _ kp: WritableKeyPath<KBOptions, Bool>) -> some View {
        Toggle(isOn: Binding(
            get: { store.options[keyPath: kp] },
            set: { v in
                var o = store.options
                o[keyPath: kp] = v
                Task { await store.applyOptions(o) }
            }
        )) {
            Text(title)
            if let detail { Text(detail) }
        }
    }
}

private struct SleepRow: View {
    let title: String
    let seconds: Int
    let range: ClosedRange<Int>
    let allowsNever: Bool
    let apply: (Int) -> Void

    var body: some View {
        Picker(title, selection: Binding(get: { seconds / 60 }, set: { apply($0 * 60) })) {
            if allowsNever { Text("从不").tag(0) }
            ForEach([1, 2, 5, 10, 15, 20, 30, 45, 60].filter { range.contains($0) && $0 > 0 }, id: \.self) {
                Text("\($0) 分钟").tag($0)
            }
            let cur = seconds / 60
            if cur > 0, ![1, 2, 5, 10, 15, 20, 30, 45, 60].contains(cur) { Text("\(cur) 分钟").tag(cur) }
        }
    }
}

/// 分组标题：系统设置那样的彩色圆角图标 + 粗体标题
private struct SettingsHeader: View {
    let title: String
    let icon: String
    let tint: Color
    init(_ title: String, icon: String, tint: Color) { self.title = title; self.icon = icon; self.tint = tint }
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(tint.gradient, in: RoundedRectangle(cornerRadius: 6))
            Text(title).font(.headline).foregroundStyle(.primary)
        }
        .padding(.bottom, 2)
    }
}
