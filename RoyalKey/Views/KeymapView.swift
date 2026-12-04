import SwiftUI

struct KeymapView: View {
    @Environment(KeyboardStore.self) private var store
    @State private var selectedIndex: Int?
    @State private var confirmReset = false

    private var selectedKey: KeyboardLayout.Key? { selectedIndex.map { store.layout.keys[$0] } }
    private var selectedSlot: Int? { selectedKey.flatMap { store.layout.slot(for: $0) } }

    var body: some View {
        VStack(spacing: 18) {
            PreviewStage {
                KeyboardDisplay(layout: store.layout, style: .flat, decoration: decoration) { i, k in
                    guard store.keymapAvailable, !store.keymapMissing, store.layout.slot(for: k) != nil else { return }
                    selectedIndex = selectedIndex == i ? nil : i
                }
            }

            Group {
                if !store.keymapAvailable {
                    ContentUnavailableView {
                        Label("2.4G 下不能改键", systemImage: "cable.connector.horizontal")
                    } description: {
                        Text("键盘经 2.4G 接收器每次只回 20 字节，原厂固件读不全键位表。到“固件”页刷增强固件 4.10.12 后 2.4G 下也能改键；或者插上 USB 线、拨到有线再来改。")
                    }
                } else if store.keymapMissing {
                    ContentUnavailableView {
                        Label("键位表没读到", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text("读取\(store.profileName(store.profile))的键位时和键盘的通信断了。为了不把别的配置档的键位写进来，先重新读取再改键。")
                    } actions: {
                        Button("重新读取") { Task { await store.reloadAll() } }
                            .disabled(store.busy)
                    }
                } else if let key = selectedKey, let slot = selectedSlot {
                    KeyInspector(key: key, slot: slot) { selectedIndex = nil }
                        .id(slot)
                } else {
                    RemapSummary(confirmReset: $confirmReset) { selectedIndex = $0 }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(.separator.opacity(0.6)))
            .overlay {
                if store.busy {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14).fill(.ultraThinMaterial)
                        VStack(spacing: 10) {
                            ProgressView()
                            Text("正在写入键盘…").foregroundStyle(.secondary)
                        }
                    }
                    .transition(.opacity)
                }
            }
        }
        .padding(24)
        .onKeyPress(.escape) { selectedIndex = nil; return .handled }
        .confirmationDialog("把「\(store.profileName(store.profile))」的所有键恢复成默认？", isPresented: $confirmReset) {
            Button("全部恢复默认", role: .destructive) { Task { await store.resetAllKeys() } }
        } message: {
            Text("只影响当前配置档。")
        }
    }

    private func decoration(_ i: Int, _ k: KeyboardLayout.Key) -> KeyDecoration {
        guard let slot = store.layout.slot(for: k) else { return KeyDecoration(dimmed: true) }
        if selectedIndex == i { return KeyDecoration(highlight: .selected, sublabel: store.isRemapped(slot: slot) ? store.action(slot: slot).shortLabel : nil) }
        let a = store.action(slot: slot)
        if a == .disabled { return KeyDecoration(highlight: .disabled, sublabel: "禁用") }
        if store.isRemapped(slot: slot) { return KeyDecoration(highlight: .remapped, sublabel: a.shortLabel) }
        return KeyDecoration()
    }
}

// MARK: - 没选中键时：已改键列表

private struct RemapSummary: View {
    @Environment(KeyboardStore.self) private var store
    @Binding var confirmReset: Bool
    let select: (Int) -> Void

    private var remapped: [(index: Int, key: KeyboardLayout.Key, slot: Int)] {
        store.layout.keys.enumerated().compactMap { i, k in
            guard let s = store.layout.slot(for: k), store.isRemapped(slot: s) else { return nil }
            return (i, k, s)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                SectionTitle("「\(store.profileName(store.profile))」的改键", detail: remapped.isEmpty ? "全部是默认键位" : "已改 \(remapped.count) 个键")
                Button("全部恢复默认…") { confirmReset = true }
                    .disabled(remapped.isEmpty || store.busy)
            }
            if remapped.isEmpty {
                VStack(spacing: 14) {
                    Image(systemName: "hand.tap.fill")
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 56, height: 56)
                        .background(Color.accentColor.opacity(0.12), in: Circle())
                    Text("点一下键盘上的任意键").font(.title3.weight(.semibold))
                    Text("改成别的按键、组合键、多媒体键或鼠标键。改动立刻写进键盘，换电脑也有效。")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center)
                    HStack(spacing: 18) {
                        legend(Color.accentColor, "已改键")
                        legend(Color(red: 0.36, green: 0.13, blue: 0.14), "已禁用")
                        legend(.clear, "正在编辑", ring: true)
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 10)], spacing: 10) {
                        ForEach(remapped, id: \.slot) { item in
                            RemapRow(key: item.key, action: store.action(slot: item.slot)) {
                                select(item.index)
                            } onReset: {
                                Task { await store.remap(slot: item.slot, to: store.layout.defaultAction(slot: item.slot)) }
                            }
                        }
                    }
                }
            }
        }
        .padding(18)
    }
}

private func legend(_ color: Color, _ text: String, ring: Bool = false) -> some View {
    HStack(spacing: 6) {
        RoundedRectangle(cornerRadius: 3)
            .fill(color)
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(ring ? Color.accentColor : .clear, lineWidth: 1.5))
            .frame(width: 14, height: 14)
        Text(text)
    }
}

private struct RemapRow: View {
    let key: KeyboardLayout.Key
    let action: KeyAction
    let onSelect: () -> Void
    let onReset: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            KeyChip(text: key.displayName)
            Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
            KeyChip(text: action.label, accent: action != .disabled, danger: action == .disabled)
            Spacer()
            Button(action: onReset) { Image(systemName: "arrow.uturn.backward") }
                .buttonStyle(.borderless).help("恢复这个键的默认功能")
                .accessibilityLabel("恢复 \(key.displayName) 的默认功能")
        }
        .padding(10)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        // 整行点了是选中这个键：读屏和键盘操作也要能选
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(key.displayName) 改成了 \(action.label)")
        .accessibilityAction { onSelect() }
    }
}

struct KeyChip: View {
    let text: String
    var accent = false
    var danger = false
    var large = false
    var body: some View {
        Text(text)
            .font(large ? .title3.weight(.semibold) : .callout.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, large ? 14 : 8).padding(.vertical, large ? 8 : 4)
            .foregroundStyle(accent || danger ? Color.white : Color.primary)
            .background(
                RoundedRectangle(cornerRadius: large ? 9 : 6)
                    .fill(danger ? AnyShapeStyle(Color.red.gradient) : accent ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(Color.secondary.opacity(0.18)))
            )
    }
}

// MARK: - 选中键时：检查器

private struct KeyInspector: View {
    @Environment(KeyboardStore.self) private var store
    let key: KeyboardLayout.Key
    let slot: Int
    let close: () -> Void

    @State private var category: ActionCatalog.Category = .common
    @State private var search = ""
    @State private var comboMod: UInt8 = 0xE0
    @State private var comboKey: UInt8 = 0x06

    private var current: KeyAction { store.action(slot: slot) }
    private var defaultAction: KeyAction { store.layout.defaultAction(slot: slot) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            HStack(spacing: 10) {
                Picker("功能分类", selection: $category) {
                    ForEach(ActionCatalog.Category.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()
                .fixedSize()
                .disabled(!search.isEmpty)
                .opacity(search.isEmpty ? 1 : 0.4)
                Spacer(minLength: 0)
            }
            ScrollView {
                if search.isEmpty && category == .combo {
                    comboBuilder
                }
                let items = search.isEmpty ? ActionCatalog.items(in: category) : ActionCatalog.search(search)
                if items.isEmpty {
                    Text("没有找到“\(search)”").foregroundStyle(.secondary).padding(.top, 20)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 8)], alignment: .leading, spacing: 8) {
                        ForEach(items) { item in
                            ActionButton(title: item.name, selected: item.action == current) { apply(item.action) }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .padding(18)
    }

    private var header: some View {
        HStack(spacing: 12) {
            KeyChip(text: key.displayName, large: true)
            Image(systemName: "arrow.right").foregroundStyle(.secondary)
            KeyChip(text: current.label, accent: current != defaultAction && current != .disabled, danger: current == .disabled, large: true)
            if current != defaultAction {
                Text("已改").font(.caption.weight(.semibold)).foregroundStyle(Color.accentColor)
            }
            Spacer(minLength: 8)
            TextField("搜索按键或功能", text: $search)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 120, maxWidth: 170)
            Button("禁用", role: .destructive) { apply(.disabled) }
                .disabled(current == .disabled)
            Button("恢复默认") { apply(defaultAction) }
                .disabled(current == defaultAction)
            Button { close() } label: { Image(systemName: "xmark.circle.fill").font(.title3) }
                .buttonStyle(.borderless).foregroundStyle(.secondary).help("关闭（Esc）")
        }
    }

    private var comboBuilder: some View {
        HStack(spacing: 10) {
            Text("自定义组合").font(.subheadline.weight(.medium))
            Picker("修饰键", selection: $comboMod) {
                ForEach(HIDKeys.modifiers.dropFirst(), id: \.code) { Text($0.name).tag($0.code) }
            }
            .labelsHidden().frame(width: 120)
            Text("+")
            Picker("按键", selection: $comboKey) {
                ForEach(HIDKeys.groups.flatMap(\.codes).filter { $0 < 0xE0 }, id: \.self) { Text(HIDKeys.name($0)).tag($0) }
            }
            .labelsHidden().frame(width: 130)
            Button("设定") { apply(.key(modifier: comboMod, code: comboKey, code2: 0)) }
                .buttonStyle(.borderedProminent)
            Spacer()
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .padding(.bottom, 8)
    }

    private func apply(_ a: KeyAction) {
        guard a != current else { return }
        Task { await store.remap(slot: slot, to: a) }
    }
}

private struct ActionButton: View {
    let title: String
    let selected: Bool
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.callout)
                .lineLimit(1).minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity, minHeight: 30)
                .padding(.horizontal, 6)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .background(RoundedRectangle(cornerRadius: 7).fill(selected ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(Color.secondary.opacity(hover ? 0.2 : 0.1))))
                .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

// MARK: - 可选功能目录

enum ActionCatalog {
    enum Category: String, CaseIterable, Identifiable {
        case common = "常用"
        case letters = "字母数字"
        case function = "功能键"
        case navigation = "编辑导航"
        case modifiers = "修饰键"
        case numpad = "小键盘"
        case media = "多媒体"
        case mouse = "鼠标"
        case combo = "组合键"
        var id: Self { self }
    }

    struct Item: Identifiable {
        let name: String
        let action: KeyAction
        var id: String { name + action.bytes.map(String.init).joined(separator: ",") }
    }

    private static func keys(_ codes: [UInt8]) -> [Item] { codes.map { Item(name: HIDKeys.name($0), action: .plain($0)) } }
    private static func special(_ list: [SpecialKey]) -> [Item] { list.map { Item(name: $0.name, action: $0.action) } }

    static func items(in c: Category) -> [Item] {
        switch c {
        case .common:
            keys([0x29, 0x39, 0x2B, 0x2A, 0x4C, 0x49, 0x28, 0x2C, 0xE0, 0xE2, 0xE3, 0xE1, 0x65])
                + special([SpecialKeys.media[0], SpecialKeys.media[4], SpecialKeys.media[5], SpecialKeys.media[6]])
                + special(Array(SpecialKeys.shortcuts.prefix(4)))
        case .letters: keys(HIDKeys.groups[0].codes + HIDKeys.groups[1].codes)
        case .function: keys(HIDKeys.groups[2].codes)
        case .navigation: keys(HIDKeys.groups[3].codes)
        case .modifiers: keys(HIDKeys.groups[4].codes)
        case .numpad: keys(HIDKeys.groups[5].codes)
        case .media: special(SpecialKeys.media)
        case .mouse: special(SpecialKeys.mouse)
        case .combo: special(SpecialKeys.shortcuts)
        }
    }

    static func search(_ q: String) -> [Item] {
        let q = q.lowercased().trimmingCharacters(in: .whitespaces)
        var seen = Set<String>()
        return Category.allCases.flatMap { items(in: $0) }
            .filter { $0.name.lowercased().contains(q) }
            .filter { seen.insert($0.id).inserted }
    }
}

extension KeyAction {
    /// 印在键帽上的短名字
    var shortLabel: String {
        var s = label
            .replacingOccurrences(of: "小键盘 ", with: "K")
            .replacingOccurrences(of: "左 ", with: "")
            .replacingOccurrences(of: "右 ", with: "R")
        if s.count > 7 { s = String(s.prefix(6)) + "…" }
        return s
    }
}
