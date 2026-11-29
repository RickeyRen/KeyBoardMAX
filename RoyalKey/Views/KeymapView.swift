import SwiftUI

struct KeymapView: View {
    @Environment(KeyboardStore.self) private var store
    @State private var selected: KeyboardLayout.Key?
    @State private var confirmReset = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("点一个键，选择它要变成什么。改动会立刻写进当前配置档。")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("恢复全部默认键位…") { confirmReset = true }
                    .disabled(store.busy)
            }

            KeyboardCanvas(selected: $selected)
                .aspectRatio(store.layout.width / store.layout.height, contentMode: .fit)
                .frame(maxWidth: .infinity)

            HStack(spacing: 16) {
                legend(color: Color.accentColor.opacity(0.25), "已改键")
                legend(color: Color.secondary.opacity(0.12), "默认")
                legend(color: Color.red.opacity(0.18), "禁用")
            }
            .font(.caption)
            Spacer()
        }
        .padding(24)
        .navigationTitle("改键")
        .sheet(item: $selected) { key in
            if let slot = store.layout.slot(for: key) {
                KeyPicker(key: key, slot: slot) { selected = nil }
            }
        }
        .confirmationDialog("把配置档 \(store.profile + 1) 的所有键恢复成默认？", isPresented: $confirmReset) {
            Button("恢复默认", role: .destructive) { Task { await store.resetAllKeys() } }
        }
    }

    private func legend(color: Color, _ text: String) -> some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 3).fill(color).frame(width: 14, height: 14)
            Text(text).foregroundStyle(.secondary)
        }
    }
}

private struct KeyboardCanvas: View {
    @Environment(KeyboardStore.self) private var store
    @Binding var selected: KeyboardLayout.Key?

    var body: some View {
        GeometryReader { geo in
            let scale = geo.size.width / store.layout.width
            ZStack(alignment: .topLeading) {
                ForEach(store.layout.keys) { key in
                    let slot = store.layout.slot(for: key)
                    KeyCap(key: key, slot: slot, isSelected: selected?.id == key.id)
                        .frame(width: key.w * scale, height: key.h * scale)
                        .offset(x: key.x * scale, y: key.y * scale)
                        .onTapGesture { if slot != nil, !store.busy { selected = key } }
                }
            }
        }
    }
}

private struct KeyCap: View {
    @Environment(KeyboardStore.self) private var store
    let key: KeyboardLayout.Key
    let slot: Int?
    let isSelected: Bool

    var body: some View {
        let action = slot.map { store.action(slot: $0) }
        let remapped = slot.map { store.isRemapped(slot: $0) } ?? false
        let disabled = action == .disabled
        RoundedRectangle(cornerRadius: 5)
            .fill(disabled ? Color.red.opacity(0.18) : remapped ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.12))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.3), lineWidth: isSelected ? 2 : 0.5))
            .overlay {
                VStack(spacing: 1) {
                    Text(key.name.replacingOccurrences(of: "\n", with: " "))
                        .font(.system(size: 10, weight: .medium))
                        .lineLimit(2)
                        .minimumScaleFactor(0.5)
                    if remapped, let action {
                        Text(action.label)
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(disabled ? Color.red : Color.accentColor)
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                    }
                }
                .padding(2)
            }
            .opacity(slot == nil ? 0.4 : 1)
            .help(slot == nil ? "\(key.name) 是硬件功能键，不能改" : "\(key.name)\(remapped ? " → \(action?.label ?? "")" : "")")
            .contentShape(Rectangle())
    }
}

private struct KeyPicker: View {
    enum Tab: String, CaseIterable { case key = "按键", combo = "组合键", media = "多媒体", mouse = "鼠标" }

    @Environment(KeyboardStore.self) private var store
    let key: KeyboardLayout.Key
    let slot: Int
    let done: () -> Void

    @State private var tab: Tab = .key
    @State private var modifier: UInt8 = 0xE0
    @State private var comboKey: UInt8 = 0x06

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("「\(key.name.replacingOccurrences(of: "\n", with: " "))」改成").font(.headline)
                Spacer()
                Text("现在：\(store.action(slot: slot).label)").foregroundStyle(.secondary)
            }
            Picker("", selection: $tab) { ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) } }
                .pickerStyle(.segmented).labelsHidden()

            ScrollView {
                switch tab {
                case .key:
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(HIDKeys.groups, id: \.title) { g in
                            Text(g.title).font(.subheadline).foregroundStyle(.secondary)
                            grid(g.codes.map { (HIDKeys.name($0), KeyAction.plain($0)) })
                        }
                    }
                case .combo:
                    VStack(alignment: .leading, spacing: 12) {
                        Picker("修饰键", selection: $modifier) {
                            ForEach(HIDKeys.modifiers.dropFirst(), id: \.code) { Text($0.name).tag($0.code) }
                        }
                        Picker("按键", selection: $comboKey) {
                            ForEach(HIDKeys.groups.flatMap(\.codes).filter { $0 < 0xE0 }, id: \.self) { Text(HIDKeys.name($0)).tag($0) }
                        }
                        Button("设为 \(KeyAction.key(modifier: modifier, code: comboKey, code2: 0).label)") {
                            apply(.key(modifier: modifier, code: comboKey, code2: 0))
                        }
                        .buttonStyle(.borderedProminent)
                        Divider()
                        Text("常用组合").font(.subheadline).foregroundStyle(.secondary)
                        grid(SpecialKeys.shortcuts.map { ($0.name, $0.action) })
                    }
                case .media:
                    grid(SpecialKeys.media.map { ($0.name, $0.action) })
                case .mouse:
                    grid(SpecialKeys.mouse.map { ($0.name, $0.action) })
                }
            }
            .frame(height: 300)

            HStack {
                Button("禁用这个键", role: .destructive) { apply(.disabled) }
                Spacer()
                Button("恢复默认") { apply(store.layout.defaultAction(slot: slot)) }
                Button("取消") { done() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding()
        .frame(width: 460)
        .disabled(store.busy)
        .overlay { if store.busy { ProgressView("正在写入…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8)) } }
    }

    private func grid(_ items: [(String, KeyAction)]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(items, id: \.0) { item in
                Button(item.0) { apply(item.1) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(store.action(slot: slot) == item.1 ? .accentColor : nil)
            }
        }
    }

    private func apply(_ a: KeyAction) {
        Task {
            await store.remap(slot: slot, to: a)
            if store.lastError == nil { done() }
        }
    }
}

extension KeyboardLayout.Key: Hashable {
    static func == (l: Self, r: Self) -> Bool { l.id == r.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}
