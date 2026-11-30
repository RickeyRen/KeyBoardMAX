import SwiftUI

struct OverviewView: View {
    @Environment(KeyboardStore.self) private var store
    @Environment(Router.self) private var router

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PreviewStage {
                    KeyboardDisplay(layout: store.layout, light: store.light, sideLight: store.sideLight)
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 14)], spacing: 14) {
                    StatTile(icon: "cpu", title: "固件版本", value: fw, detail: "设备编号 \(store.deviceID.map(String.init) ?? "—")")
                    StatTile(icon: "bolt.horizontal", title: "回报率", value: "\(store.reportRate) Hz", detail: "响应间隔 \(String(format: "%.1f", 1000.0 / Double(store.reportRate))) ms") {
                        router.page = .settings
                    }
                    StatTile(icon: "sparkles", title: "主灯效", value: LightMode.find(store.light.mode)?.name ?? "未知",
                             detail: store.light.mode == 0 ? "背光已关闭" : "亮度 \(store.light.brightness)/4\(store.light.rainbow ? " · 炫彩" : "")") {
                        router.page = .lighting
                    }
                    StatTile(icon: "keyboard", title: "已改键", value: "\(remappedCount) 个",
                             detail: "在「\(store.profileName(store.profile))」") {
                        router.page = .keys
                    }
                    StatTile(icon: store.options.macMode ? "apple.logo" : "pc", title: "系统模式",
                             value: store.options.macMode ? "Mac" : "Windows",
                             detail: [store.options.winLock ? "Win 键已锁" : nil, store.options.wasdArrowSwap ? "WASD↔方向键" : nil]
                                .compactMap { $0 }.joined(separator: " · ").nilIfEmpty ?? "默认键位布局") {
                        router.page = .settings
                    }
                    StatTile(icon: "timer", title: "去抖动", value: "约 \(String(format: "%.1f", Double(store.debounce) * 2.47)) ms", detail: "\(store.debounce) 次扫描，防止一次按下被识别成两次") {
                        router.page = .settings
                    }
                }

                if let id = store.deviceID, !KeyboardStore.knownDeviceIDs.contains(id) {
                    Label("这把键盘报告的设备编号（\(id)）不是已知的 Y98 / D98，部分功能可能对不上。", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
            .padding(24)
            .frame(maxWidth: 1100)
            .frame(maxWidth: .infinity)
        }
    }

    private var fw: String { store.firmware.map { String(format: "%X.%02X", $0 >> 8, $0 & 0xFF) } ?? "—" }

    private var remappedCount: Int {
        store.layout.keys.compactMap { store.layout.slot(for: $0) }.filter { store.isRemapped(slot: $0) }.count
    }
}

private struct StatTile: View {
    let icon: String
    let title: String
    let value: String
    let detail: String
    var action: (() -> Void)?
    @State private var hover = false

    var body: some View {
        Button { action?() } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 34, height: 34)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.subheadline).foregroundStyle(.secondary)
                    Text(value).font(.title2.weight(.semibold)).lineLimit(1)
                    Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                if action != nil {
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary).opacity(hover ? 1 : 0)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(hover && action != nil ? Color.accentColor.opacity(0.5) : Color(nsColor: .separatorColor).opacity(0.6)))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .allowsHitTesting(action != nil)
        .onHover { hover = $0 }
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
