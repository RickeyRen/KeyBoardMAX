import SwiftUI
import UniformTypeIdentifiers

/// 离线固件工具：打开原厂固件包、查看信息、改侧灯出厂默认值、导出改好的包。
/// 这一页不跟键盘通信，也不会刷机。
struct FirmwareView: View {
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
                Text("导出的是跟原厂下载格式一样的压缩包。这个版本还不能刷进键盘：刷机有变砖风险，详见 固件调研.md。")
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
