import SwiftUI
import UniformTypeIdentifiers

/// 固件页：把驱动内置的改进固件刷进键盘（自动备份、恢复配置），键盘停在刷机模式时可以救砖。
/// 原来的离线固件文件工具放在“固件文件工具”里。
struct FirmwareView: View {
    @Environment(KeyboardStore.self) private var store
    @State private var confirm: (fw: ImprovedFirmware, rescue: Bool)?
    @State private var bootPID: Int?
    @State private var showFileTool = false

    var body: some View {
        Form {
            if store.flashPhase != .idle { progressSection }

            if store.isConnected {
                keyboardSection
                if let fw = store.improvedFirmware {
                    improvedSection(fw)
                } else {
                    Section {
                        Text("这把键盘（设备号 \(store.deviceID.map(String.init) ?? "未知")）没有对应的改进固件。").foregroundStyle(.secondary)
                    }
                }
            } else if !store.isFlashing {
                if let pid = bootPID, let fw = ImprovedFirmware.forBootPID(pid) {
                    rescueSection(fw)
                } else {
                    Section {
                        Label("没有连接键盘", systemImage: "cable.connector.slash").foregroundStyle(.secondary)
                    } footer: {
                        Text("用 USB 线连上键盘后这里可以刷改进固件。\n如果键盘刷坏了、插上没反应：拔掉线等 3 秒，按住 Esc 再插上，键盘会进入刷机模式，这一页会出现“救砖”。")
                    }
                }
            }

            Section {
                Button("打开固件文件工具…") { showFileTool = true }
            } footer: {
                Text("离线查看原厂固件包、改出厂默认值并导出给原厂驱动用。不会往键盘写东西。")
            }
        }
        .formStyle(.grouped)
        .task { await watchBootDevice() }
        .sheet(isPresented: $showFileTool) {
            VStack(spacing: 0) {
                FirmwareFileToolView().frame(minWidth: 640, minHeight: 560)
                Divider()
                HStack { Spacer(); Button("关闭") { showFileTool = false }.keyboardShortcut(.cancelAction) }.padding(12)
            }
        }
        .alert(confirm?.rescue == true ? "救砖：刷入改进固件？" : "刷入改进固件？",
               isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
               presenting: confirm) { c in
            Button("取消", role: .cancel) {}
            Button(c.rescue ? "开始救砖" : "开始刷机") {
                Task { await store.flashImproved(c.fw, rescue: c.rescue) }
            }
        } message: { c in
            Text(c.rescue
                 ? "键盘现在停在刷机模式，会直接写入\(c.fw.title)的改进固件 v\(c.fw.version)，大约 1 分钟。键盘里的设置会变成默认值。期间不要拔线。"
                 : "大约 1 分钟。键盘会先重启进刷机模式，写完再自己重启。\n刷机会把键盘里的设置恢复成默认值：驱动会先自动备份全部配置（同时存一份文件），刷完自动恢复。\n期间不要拔线、不要拨电源开关。")
        }
    }

    // MARK: 状态

    private var keyboardSection: some View {
        Section {
            LabeledContent("键盘", value: store.colorway.shortName)
            LabeledContent("主板", value: store.improvedFirmware?.title ?? "未知")
            LabeledContent("固件版本", value: store.firmware.map { String(format: "%X.%02X", $0 >> 8, $0 & 0xFF) } ?? "—")
            LabeledContent("设备号", value: store.deviceID.map(String.init) ?? "—")
            LabeledContent("改进固件") {
                Text(patchStatus).foregroundStyle(patchTint)
            }
        } header: {
            Label("这把键盘", systemImage: "keyboard")
        }
    }

    private var patchStatus: String {
        let latest = store.improvedFirmware?.version
        switch store.firmwarePatch {
        case nil: return "没有（原厂固件）"
        case 0: return "早期改进固件（没有版本号）"
        case let v?:
            guard let latest else { return "改进固件 v\(v)" }
            if v == latest { return "改进固件 v\(v)（已是最新）" }
            return v < latest ? "改进固件 v\(v)，可以升级到 v\(latest)" : "改进固件 v\(v)（比驱动内置的 v\(latest) 新）"
        }
    }

    private var patchTint: Color {
        guard let v = store.firmwarePatch, let latest = store.improvedFirmware?.version else { return .orange }
        return v >= latest ? .green : .orange
    }

    private func improvedSection(_ fw: ImprovedFirmware) -> some View {
        Section {
            ForEach(fw.notes, id: \.self) { n in
                Label(n, systemImage: "checkmark.circle").symbolRenderingMode(.hierarchical)
            }
            HStack {
                Spacer()
                Button(store.firmwarePatch == fw.version ? "重新刷入" : "刷入改进固件 v\(fw.version)") {
                    confirm = (fw, false)
                }
                .buttonStyle(.borderedProminent)
                .disabled(store.isFlashing || store.busy)
            }
        } header: {
            Label("驱动内置：\(fw.title)改进固件 v\(fw.version)", systemImage: "memorychip")
        } footer: {
            Text("刷机前自动备份全部配置（键位、灯效、回报率、去抖、休眠、三模切换方式、键盘身份），刷完自动恢复。备份文件同时存在“应用支持/RoyalKey/刷机前备份”。\n固件里带救砖入口：万一刷坏，拔线后按住 Esc 再插上就能重刷。")
        }
    }

    private func rescueSection(_ fw: ImprovedFirmware) -> some View {
        Section {
            Label("键盘停在刷机模式（\(fw.title)）", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            HStack {
                Spacer()
                Button("救砖：刷入改进固件 v\(fw.version)") { confirm = (fw, true) }
                    .buttonStyle(.borderedProminent)
                    .disabled(store.isFlashing)
            }
        } footer: {
            Text("键盘现在没有正常的配置接口，没法备份，刷完后设置是默认值。之前从这一页刷过机的话，可以在设置页用“刷机前备份”文件夹里的备份恢复。")
        }
    }

    // MARK: 进度

    private var progressSection: some View {
        Section {
            switch store.flashPhase {
            case let .done(msg):
                Label(msg, systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                closeRow
            case let .failed(msg):
                Label(msg, systemImage: "xmark.octagon.fill").foregroundStyle(.red).textSelection(.enabled)
                if let url = store.lastFlashBackup {
                    Button("在访达中显示刷机前的备份") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                }
                closeRow
            default:
                VStack(alignment: .leading, spacing: 8) {
                    Text(phaseText).font(.headline)
                    if case let .writing(sent, total) = store.flashPhase {
                        ProgressView(value: Double(sent), total: Double(total))
                        Text("\(sent) / \(total) 包").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Text("不要拔线、不要拨电源开关。").font(.caption).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
        } header: {
            Label("刷机", systemImage: "arrow.down.circle")
        }
    }

    private var closeRow: some View {
        HStack { Spacer(); Button("好") { store.clearFlashResult() } }
    }

    private var phaseText: String {
        switch store.flashPhase {
        case .backingUp: "1/5 备份当前配置…"
        case .enteringBoot: "2/5 让键盘进入刷机模式…"
        case .waitingBoot: "2/5 等待刷机设备出现…"
        case .writing: "3/5 写入固件…"
        case .finishing: "3/5 校验…"
        case .rebooting: "4/5 键盘重启中，等它回来…"
        case .restoring: "5/5 恢复原来的配置…"
        default: ""
        }
    }

    /// 没连着正常接口时，每秒看一下有没有停在刷机模式的键盘
    private func watchBootDevice() async {
        let pids = ImprovedFirmware.all.map(\.bootPID)
        while !Task.isCancelled {
            if store.isConnected || store.isFlashing {
                bootPID = nil
            } else {
                bootPID = FirmwareFlasher.bootDevices(pids: pids).first.map(FirmwareFlasher.productID)
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}

/// 离线固件工具：打开原厂固件包、查看信息、改侧灯出厂默认值、导出改好的包。
/// 不跟键盘通信，也不会刷机（从固件页的“固件文件工具”打开）。
struct FirmwareFileToolView: View {
    @State private var original: FirmwareImage?
    @State private var edited: FirmwareImage?
    @State private var fileName = ""
    @State private var importing = false
    @State private var exporting: FirmwareFile?
    @State private var error: String?

    var body: some View {
        Group {
            if let original, let edited {
                loaded(original: original, edited: edited)
            } else {
                ContentUnavailableView {
                    Label("打开固件包", systemImage: "memorychip")
                } description: {
                    Text("选择原厂驱动下载的固件文件（比如 634_v410），可以查看内容、修改出厂默认值并导出。\n这一页只处理文件，不会往键盘写任何东西。")
                } actions: {
                    Button("选择文件…") { importing = true }.buttonStyle(.borderedProminent)
                }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            do {
                let url = try result.get()
                let ok = url.startAccessingSecurityScopedResource()
                defer { if ok { url.stopAccessingSecurityScopedResource() } }
                let img = try FirmwareImage(fileData: Data(contentsOf: url))
                original = img
                edited = img
                fileName = url.lastPathComponent
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
        .fileExporter(isPresented: Binding(get: { exporting != nil }, set: { if !$0 { exporting = nil } }),
                      document: exporting, contentType: .data,
                      defaultFilename: fileName.isEmpty ? "firmware-patched.bin" : "\(fileName)-patched.bin") { _ in
            exporting = nil
        }
        .alert("打不开这个文件", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好") {}
        } message: {
            Text(error ?? "")
        }
    }

    private func loaded(original: FirmwareImage, edited: FirmwareImage) -> some View {
        let changes = edited.diff(from: original)
        return Form {
            Section {
                LabeledContent("文件", value: fileName)
                LabeledContent("识别结果", value: original.knownName ?? "未知版本（不是已知的原厂包）")
                LabeledContent("大小", value: "\(original.raw.count) 字节（解压后）")
                LabeledContent("升级数据", value: "\(original.payload.count) 字节 · \(original.packetCount) 包")
                LabeledContent("字节和", value: String(format: "0x%06X", edited.byteSum & 0xFFFFFF))
                LabeledContent("SHA-256") {
                    Text(edited.sha256).font(.caption.monospaced()).textSelection(.enabled).lineLimit(2)
                }
            } header: {
                Label("固件信息", systemImage: "memorychip")
            }

            if let side = edited.defaultSideLight {
                Section {
                    Picker("模式", selection: sideBinding(side, \.mode)) {
                        ForEach(LightMode.side) { Text($0.name).tag($0.id) }
                    }
                    Stepper("亮度 \(side.brightness)/\(LightSetting.maxBrightness)",
                            value: sideBinding(side, \.brightness), in: 0...LightSetting.maxBrightness)
                    Stepper("速度 \(side.speed)/\(LightSetting.maxSpeed)",
                            value: sideBinding(side, \.speed), in: 0...LightSetting.maxSpeed)
                    Toggle("炫彩", isOn: sideBinding(side, \.rainbow))
                    ColorPicker("颜色", selection: Binding(
                        get: { Color(red: Double(side.color.r) / 255, green: Double(side.color.g) / 255, blue: Double(side.color.b) / 255) },
                        set: { c in
                            guard let n = NSColor(c).usingColorSpace(.sRGB) else { return }
                            var s = side
                            s.color = RGB(r: UInt8(n.redComponent * 255), g: UInt8(n.greenComponent * 255), b: UInt8(n.blueComponent * 255))
                            apply(s)
                        }
                    ), supportsOpacity: false)
                    .disabled(side.rainbow)
                } header: {
                    Label("侧灯出厂默认值", systemImage: "light.strip.2")
                } footer: {
                    Text("键盘“恢复出厂设置”后侧灯会用这里的值（推测，未在真机验证）。")
                }
            }

            Section {
                if changes.isEmpty {
                    Text("还没有修改。").foregroundStyle(.secondary)
                } else {
                    ForEach(changes, id: \.lowerBound) { r in
                        LabeledContent(String(format: "0x%05X", r.lowerBound)) {
                            Text(hex(original.raw[r]) + "  →  " + hex(edited.raw[r])).font(.callout.monospaced())
                        }
                    }
                    Label(edited.onlyDataChanged(comparedTo: original) ? "只改了数据区，代码没动" : "改动超出了数据区",
                          systemImage: edited.onlyDataChanged(comparedTo: original) ? "checkmark.shield" : "xmark.octagon")
                        .foregroundStyle(edited.onlyDataChanged(comparedTo: original) ? .green : .red)
                }
                HStack {
                    Button("撤销全部修改") { self.edited = original }.disabled(changes.isEmpty)
                    Spacer()
                    Button("打开其他文件…") { importing = true }
                    Button("导出…") {
                        if let data = try? edited.compressedFileData() { exporting = FirmwareFile(data: data) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(changes.isEmpty)
                }
            } header: {
                Label("修改", systemImage: "pencil.and.list.clipboard")
            } footer: {
                Text("导出的是跟原厂下载格式一样的压缩包，给原厂驱动用。驱动自己只刷内置的改进固件。")
            }
        }
        .formStyle(.grouped)
    }

    private func sideBinding<V>(_ side: LightSetting, _ kp: WritableKeyPath<LightSetting, V>) -> Binding<V> {
        Binding(get: { side[keyPath: kp] }, set: { v in var s = side; s[keyPath: kp] = v; apply(s) })
    }

    private func apply(_ s: LightSetting) {
        do { try edited?.setDefaultSideLight(s) } catch { self.error = error.localizedDescription }
    }

    private func hex(_ b: ArraySlice<UInt8>) -> String { b.map { String(format: "%02X", $0) }.joined(separator: " ") }
}

struct FirmwareFile: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}
