import SwiftUI

struct LightingView: View {
    @Environment(KeyboardStore.self) private var store

    var body: some View {
        Form {
            LightEditor(title: "主灯效", modes: LightMode.all, setting: store.light) { s in
                await store.applyLight(s, side: false)
            }
            LightEditor(title: "侧灯", modes: LightMode.side, setting: store.sideLight) { s in
                await store.applyLight(s, side: true)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("灯光")
    }
}

/// 改完先停 0.35 秒再写入，拖动滑块时不会一直狂发命令。
private struct LightEditor: View {
    let title: String
    let modes: [LightMode]
    let setting: LightSetting
    let apply: (LightSetting) async -> Void

    @State private var draft = LightSetting()
    @State private var pending: Task<Void, Never>?

    private var mode: LightMode? { modes.first { $0.id == draft.mode } }

    var body: some View {
        Section(title) {
            Picker("效果", selection: $draft.mode) {
                ForEach(modes) { Text($0.name).tag($0.id) }
                if mode == nil { Text("其他（\(draft.mode)）").tag(draft.mode) }
            }
            if draft.mode != 0 {
                Slider(value: byteBinding(\.brightness), in: 0...Double(LightSetting.maxBrightness), step: 1) {
                    Text("亮度")
                } minimumValueLabel: { Image(systemName: "sun.min") } maximumValueLabel: { Image(systemName: "sun.max") }

                if mode?.hasSpeed ?? true {
                    Slider(value: byteBinding(\.speed), in: 0...Double(LightSetting.maxSpeed), step: 1) {
                        Text("速度")
                    } minimumValueLabel: { Image(systemName: "tortoise") } maximumValueLabel: { Image(systemName: "hare") }
                }
                if let opts = mode?.options, !opts.isEmpty {
                    Picker("方向", selection: $draft.option) {
                        ForEach(Array(opts.enumerated()), id: \.offset) { Text($1).tag(UInt8($0)) }
                    }
                    .pickerStyle(.segmented)
                }
                if mode?.hasColor ?? true {
                    Toggle("炫彩（彩虹色）", isOn: $draft.rainbow)
                    if !draft.rainbow {
                        ColorPicker("颜色", selection: colorBinding, supportsOpacity: false)
                        HStack(spacing: 8) {
                            Text("快速选色").foregroundStyle(.secondary)
                            Spacer()
                            ForEach((RGB.presets + [.white]), id: \.self) { c in
                                Button { draft.color = c } label: {
                                    Circle().fill(Color(rgb: c)).frame(width: 20, height: 20)
                                        .overlay(Circle().stroke(.separator))
                                        .overlay(Circle().stroke(Color.accentColor, lineWidth: 2).padding(-3).opacity(draft.color == c ? 1 : 0))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        }
        .onAppear { draft = setting }
        .onChange(of: setting) { _, new in if pending == nil { draft = new } }
        .onChange(of: draft) { _, new in
            guard new != setting else { return }
            pending?.cancel()
            pending = Task {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                await apply(new)
                pending = nil
            }
        }
    }

    private func byteBinding(_ kp: WritableKeyPath<LightSetting, UInt8>) -> Binding<Double> {
        Binding(get: { Double(draft[keyPath: kp]) }, set: { draft[keyPath: kp] = UInt8($0.rounded()) })
    }

    private var colorBinding: Binding<Color> {
        Binding(get: { Color(rgb: draft.color) }, set: { draft.color = RGB(color: $0) })
    }
}

extension Color {
    init(rgb: RGB) { self.init(red: Double(rgb.r) / 255, green: Double(rgb.g) / 255, blue: Double(rgb.b) / 255) }
}

extension RGB {
    init(color: Color) {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? .white
        self.init(r: UInt8((ns.redComponent * 255).rounded()), g: UInt8((ns.greenComponent * 255).rounded()), b: UInt8((ns.blueComponent * 255).rounded()))
    }
}
