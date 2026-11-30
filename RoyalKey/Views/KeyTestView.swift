import SwiftUI
import AppKit

/// 按键测试：按下的键实时亮起，按过的键变绿，方便检查有没有坏轴、连击。
/// 只在本窗口处于前台时监听键盘（用的是 App 内事件监听，不需要“输入监控”权限）。
struct KeyTestView: View {
    @Environment(KeyboardStore.self) private var store
    @State private var pressed: Set<UInt8> = []
    @State private var tested: Set<UInt8> = []
    @State private var counts: [UInt8: Int] = [:]
    @State private var last: [(name: String, time: Date)] = []
    @State private var monitor: Any?

    private var testable: [KeyboardLayout.Key] { store.layout.keys.filter { $0.hid != 0 } }

    var body: some View {
        VStack(spacing: 18) {
            PreviewStage {
                KeyboardDisplay(layout: store.layout) { _, k in
                    if pressed.contains(k.hid) { return KeyDecoration(highlight: .pressed) }
                    if tested.contains(k.hid) {
                        let n = counts[k.hid] ?? 0
                        return KeyDecoration(highlight: .tested, sublabel: n > 1 ? "×\(n)" : nil)
                    }
                    return KeyDecoration(dimmed: k.hid == 0)
                }
            }

            HStack(alignment: .top, spacing: 18) {
                progressCard
                historyCard
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .padding(24)
        .onAppear(perform: startMonitor)
        .onDisappear(perform: stopMonitor)
    }

    private var progressCard: some View {
        let done = testable.filter { tested.contains($0.hid) }.count
        return VStack(alignment: .leading, spacing: 14) {
            SectionTitle("测试进度", detail: "\(done) / \(testable.count)")
            ProgressView(value: Double(done), total: Double(testable.count))
                .tint(.green)
            Text(done == testable.count ? "全部按键都正常响应了 🎉" : "依次按下键盘上的每个键。按过的键会变绿，同一个键按了几次会标在键帽上。")
                .foregroundStyle(.secondary)
            Text("说明：FN 键和多媒体组合键由键盘自己处理，电脑收不到，这里不计入。在 Mac 上 F1–F12 默认可能被系统用作亮度、音量键。")
                .font(.caption).foregroundStyle(.tertiary)
            Spacer()
            Button("重新开始") {
                tested = []; counts = [:]; last = []
            }
            .disabled(tested.isEmpty)
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.separator.opacity(0.6)))
    }

    private var historyCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle("最近按下")
            if last.isEmpty {
                Text("等待按键…").foregroundStyle(.tertiary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(last.enumerated()), id: \.offset) { i, e in
                            HStack {
                                KeyChip(text: e.name, accent: i == 0)
                                Spacer()
                                if i < last.count - 1 {
                                    let gap = e.time.timeIntervalSince(last[i + 1].time) * 1000
                                    Text(gap < 1000 ? "+\(Int(gap)) ms" : "")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(gap < 40 ? Color.orange : Color.secondary)
                                        .help(gap < 40 ? "两次按键间隔很短，可能是连击" : "")
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding(18)
        .frame(width: 280)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.separator.opacity(0.6)))
    }

    // MARK: 事件监听

    private func startMonitor() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { event in
            guard let hid = MacKeyCodes.hid[event.keyCode] else { return event }
            switch event.type {
            case .keyDown:
                if !event.isARepeat { down(hid) }
            case .keyUp:
                pressed.remove(hid)
            case .flagsChanged:
                if pressed.contains(hid) { pressed.remove(hid) } else { down(hid) }
            default: break
            }
            // 吞掉事件：测试时不要触发快捷键或发出提示音（⌘Q 等系统组合仍然有效）
            return event.modifierFlags.contains(.command) && event.type == .keyDown && hid != 0xE3 && hid != 0xE7 ? event : nil
        }
    }

    private func down(_ hid: UInt8) {
        pressed.insert(hid)
        tested.insert(hid)
        counts[hid, default: 0] += 1
        last.insert((HIDKeys.name(hid), .now), at: 0)
        if last.count > 40 { last.removeLast() }
    }

    private func stopMonitor() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        pressed = []
    }
}

/// macOS 虚拟键码 → HID 键码
enum MacKeyCodes {
    static let hid: [UInt16: UInt8] = [
        0x00: 0x04, 0x01: 0x16, 0x02: 0x07, 0x03: 0x09, 0x04: 0x0B, 0x05: 0x0A, 0x06: 0x1D, 0x07: 0x1B,
        0x08: 0x06, 0x09: 0x19, 0x0A: 0x64, 0x0B: 0x05, 0x0C: 0x14, 0x0D: 0x1A, 0x0E: 0x08, 0x0F: 0x15,
        0x10: 0x1C, 0x11: 0x17, 0x12: 0x1E, 0x13: 0x1F, 0x14: 0x20, 0x15: 0x21, 0x16: 0x23, 0x17: 0x22,
        0x18: 0x2E, 0x19: 0x26, 0x1A: 0x24, 0x1B: 0x2D, 0x1C: 0x25, 0x1D: 0x27, 0x1E: 0x30, 0x1F: 0x12,
        0x20: 0x18, 0x21: 0x2F, 0x22: 0x0C, 0x23: 0x13, 0x24: 0x28, 0x25: 0x0F, 0x26: 0x0D, 0x27: 0x34,
        0x28: 0x0E, 0x29: 0x33, 0x2A: 0x31, 0x2B: 0x36, 0x2C: 0x38, 0x2D: 0x11, 0x2E: 0x10, 0x2F: 0x37,
        0x30: 0x2B, 0x31: 0x2C, 0x32: 0x35, 0x33: 0x2A, 0x35: 0x29,
        0x36: 0xE7, 0x37: 0xE3, 0x38: 0xE1, 0x39: 0x39, 0x3A: 0xE2, 0x3B: 0xE0, 0x3C: 0xE5, 0x3D: 0xE6, 0x3E: 0xE4,
        0x41: 0x63, 0x43: 0x55, 0x45: 0x57, 0x47: 0x53, 0x4B: 0x54, 0x4C: 0x58, 0x4E: 0x56,
        0x52: 0x62, 0x53: 0x59, 0x54: 0x5A, 0x55: 0x5B, 0x56: 0x5C, 0x57: 0x5D, 0x58: 0x5E, 0x59: 0x5F, 0x5B: 0x60, 0x5C: 0x61,
        0x60: 0x3E, 0x61: 0x3F, 0x62: 0x40, 0x63: 0x3C, 0x64: 0x41, 0x65: 0x42, 0x67: 0x44, 0x69: 0x68,
        0x6B: 0x69, 0x6D: 0x43, 0x6F: 0x45, 0x71: 0x6A, 0x72: 0x49, 0x73: 0x4A, 0x74: 0x4B, 0x75: 0x4C,
        0x76: 0x3D, 0x77: 0x4D, 0x78: 0x3B, 0x79: 0x4E, 0x7A: 0x3A, 0x7B: 0x50, 0x7C: 0x4F, 0x7D: 0x51, 0x7E: 0x52,
    ]
}
