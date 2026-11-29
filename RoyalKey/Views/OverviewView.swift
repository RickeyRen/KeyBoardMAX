import SwiftUI

struct OverviewView: View {
    @Environment(KeyboardStore.self) private var store

    var body: some View {
        Form {
            Section("设备") {
                LabeledContent("型号", value: "ROYALAXE Y98")
                LabeledContent("连接方式", value: "USB 有线")
                LabeledContent("固件版本") {
                    Text(store.firmware.map { String(format: "%X.%02X", $0 >> 8, $0 & 0xFF) } ?? "—")
                }
                LabeledContent("设备编号") {
                    if let id = store.deviceID {
                        Text("\(id)")
                        if id != KeyboardStore.expectedDeviceID {
                            Text("（不是 Y98 的 634，部分功能可能对不上）").foregroundStyle(.orange)
                        }
                    } else { Text("—") }
                }
            }
            Section("当前配置档") {
                LabeledContent("配置档", value: "\(store.profile + 1)")
                LabeledContent("回报率", value: "\(store.reportRate) Hz")
                LabeledContent("主灯效", value: LightMode.find(store.light.mode)?.name ?? "未知（\(store.light.mode)）")
                LabeledContent("侧灯", value: LightMode.find(store.sideLight.mode)?.name ?? "未知")
                LabeledContent("系统模式", value: store.options.macMode ? "Mac" : "Windows")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("概览")
    }
}
