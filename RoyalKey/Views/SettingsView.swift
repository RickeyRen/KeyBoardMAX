import SwiftUI

struct SettingsView: View {
    @Environment(KeyboardStore.self) private var store
    @State private var confirmReset = false

    var body: some View {
        Form {
            Section("按键") {
                optionToggle("Mac 模式", "把 Alt/Win 当作 Option/Command", \.macMode)
                optionToggle("锁定 Win 键", "打游戏时防误触", \.winLock)
                optionToggle("WASD 和方向键互换", nil, \.wasdArrowSwap)
            }

            Section("性能") {
                Picker("回报率", selection: Binding(
                    get: { store.reportRate },
                    set: { hz in Task { await store.applyReportRate(hz) } }
                )) {
                    ForEach(Proto.reportRates, id: \.hz) { Text("\($0.hz) Hz").tag($0.hz) }
                }
                Stepper(value: Binding(
                    get: { Int(store.debounce) },
                    set: { v in Task { await store.applyDebounce(UInt8(v)) } }
                ), in: 0...10) {
                    LabeledContent("去抖动时间", value: "\(store.debounce) ms")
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
                Text("无线休眠")
            } footer: {
                Text("只影响 2.4G 和蓝牙模式，蓝牙和 2.4G 设成一样。")
            }

            Section {
                Button("恢复出厂设置…", role: .destructive) { confirmReset = true }
            } footer: {
                Text("会清掉所有配置档里的改键、宏和灯效。")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("键盘设置")
        .disabled(store.busy)
        .confirmationDialog("确定要恢复出厂设置吗？", isPresented: $confirmReset) {
            Button("恢复出厂设置", role: .destructive) { Task { await store.factoryReset() } }
        } message: {
            Text("所有改键、宏和灯光设置都会被清除，无法撤销。")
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
