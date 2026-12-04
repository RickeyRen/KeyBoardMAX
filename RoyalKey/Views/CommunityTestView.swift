import SwiftUI
import UniformTypeIdentifiers

/// 社区测试页：帮别家同芯片键盘验证移植过去的增强固件。
/// 三个阶段一步步来（见 ExperimentalFirmware.swift），每一步的结果记在本机，最后生成测试报告发给维护者。
struct CommunityTestView: View {
    @Environment(KeyboardStore.self) private var store
    @AppStorage("experimentalFirmware") private var enabled = false
    @State private var bootList: [FirmwareFlasher.BootDevice] = []
    @State private var rescueConfirmed = false
    @State private var confirm: (ExperimentalModel, Int)?
    @State private var report: String?
    @State private var exporting = false
    /// 记录变了就加 1，让界面重新读
    @State private var tick = 0
    @State private var clearTarget: ExperimentalModel?
    private let catalog = ExperimentalCatalog.bundled

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                riskCard
                if store.flashPhase != .idle { progressCard }
                if store.isConnected {
                    if let m = store.experimentalModel {
                        modelHeader(m)
                        stages(m)
                    } else if store.isForeign {
                        FWCard {
                            Label("这把键盘（设备号 \(store.deviceID.map(String.init) ?? "未知")）还没有移植好的增强固件。下面是目前能测的型号。",
                                  systemImage: "questionmark.circle").foregroundStyle(.secondary)
                        }
                    } else {
                        FWCard {
                            Label("连着的是御斧 Y98 / D98：它的增强固件已经真机验证过，请到“固件”页刷。这一页是给别家键盘用的。",
                                  systemImage: "checkmark.seal").foregroundStyle(.secondary)
                        }
                    }
                } else if !store.isFlashing {
                    if let dev = bootList.first, bootList.count == 1,
                       let id = FlashRecords.experimentalIdentity(bootPID: dev.productID) {
                        rescueCard(id.model, interrupted: id.interrupted, device: dev)
                    } else if bootList.count > 1 {
                        FWCard {
                            Label("同时插着不止一个刷机模式的设备，分不清该救哪一把。请只留要救的这把键盘。", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        }
                    } else {
                        FWCard {
                            Label("用 USB 线插上要测试的键盘，三模开关拨到有线。", systemImage: "cable.connector")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                catalogCard
            }
            .padding(24)
            .frame(maxWidth: 1000)
            .frame(maxWidth: .infinity)
        }
        .task { await watch() }
        .confirmationDialog(clearTarget.map { "清空 \($0.name) 的测试记录？" } ?? "", isPresented: Binding(
            get: { clearTarget != nil }, set: { if !$0 { clearTarget = nil } }
        ), presenting: clearTarget) { m in
            Button("清空", role: .destructive) { CommunityTests.reset(m.devID); tick += 1 }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("第 2、3 阶段会重新锁上，要再做一遍第 1、2 阶段（各刷一次机）才能继续；测试报告里也不会再有这些结果。")
        }
        .alert("确认", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), presenting: confirm) { c in
            Button("取消", role: .cancel) {}
            Button("开始") { Task { await run(c.0, stage: c.1) } }
        } message: { c in
            Text(confirmText(c.0, stage: c.1))
        }
        .sheet(isPresented: Binding(get: { report != nil }, set: { if !$0 { report = nil } })) { reportSheet }
    }

    // MARK: 卡片

    private var riskCard: some View {
        FWCard {
            HStack(alignment: .top, spacing: 14) {
                IconBadge(icon: "exclamationmark.triangle.fill", tint: .orange)
                VStack(alignment: .leading, spacing: 6) {
                    Text("实验性固件：只在仿真里验证过").font(.headline)
                    Text("这些型号我们没有实物。增强固件是从御斧 Y98 移植过去的，只在电脑上的仿真里通过了检查，按键接线、灯光、实际时序都没有在真机上确认过。刷坏的话可能要靠救砖入口才能救回来；救砖入口本身在这款键盘上可不可用，正是第 2 阶段要验证的。\n刷第三方固件会失去原厂保修。每一步都会把键盘设置恢复成出厂默认。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func modelHeader(_ m: ExperimentalModel) -> some View {
        let _ = tick
        let rec = CommunityTests.record(m.devID)
        return FWCard {
            HStack(alignment: .top, spacing: 14) {
                IconBadge(icon: "keyboard", tint: .accentColor)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(m.name).font(.title3.weight(.semibold))
                        statusBadge(m.status)
                    }
                    Text("设备号 \(String(m.devID)) · 键盘上现在是 \(store.firmwareVersionText ?? "—")\(store.firmwarePatch.map { "（增强固件 \($0)）" } ?? "") · 移植基于原厂 \(m.stockVersionText)")
                        .font(.callout).foregroundStyle(.secondary)
                    if m.testers > 0 {
                        Text("已有 \(m.testers) 人提交了完整测试报告").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 8) {
                    Button("生成测试报告…") { report = makeReport(m) }
                    Button("清空这把的测试记录", role: .destructive) { clearTarget = m }
                        .buttonStyle(.link).font(.caption)
                        .disabled(store.isFlashing || rec.checked == nil)
                }
            }
        }
    }

    private func stages(_ m: ExperimentalModel) -> some View {
        let _ = tick
        let r = CommunityTests.record(m.devID)
        let busy = store.isFlashing || store.busy || store.viaReceiver
        return VStack(alignment: .leading, spacing: 14) {
            if store.viaReceiver {
                Label("现在经 2.4G 接收器连着，不能刷机。请插上 USB 线、把键盘拨到有线。", systemImage: "cable.connector.horizontal")
                    .font(.callout).foregroundStyle(.orange)
            }
            stageCard(1, title: "核对并刷回原厂固件", done: r.stockFlashed != nil,
                      detail: "核对设备号和 USB 产品 ID，然后刷一次原厂 \(m.stockVersionText) 固件（从厂商服务器下载、核对校验值）。刷得进、键盘正常回来，说明这把键盘的刷机通路是好的。键盘上原厂版本不是 \(m.stockVersionText) 的，这一步也会统一成它。",
                      result: r.stockFlashed.map { "通过 · \($0.formatted(date: .abbreviated, time: .shortened))" },
                      action: "刷回原厂固件", enabled: !busy) { confirm = (m, 1) }
            stageCard(2, title: "验证救砖入口", done: r.rescueEntered != nil,
                      detail: "刷一个只加了救砖入口的版本（其他和原厂完全一样）。刷完按提示：拔掉 USB 线，按住 Esc 不放，再插上线。驱动看到键盘进了刷机模式就算通过，随后自动刷回原厂。通过以后，就算后面刷坏了也能用同样的办法救回来。",
                      result: r.rescueEntered.map { "通过 · \($0.formatted(date: .abbreviated, time: .shortened))" },
                      action: "开始验证救砖入口", enabled: !busy && r.stockFlashed != nil) { confirm = (m, 2) }
            stageCard(3, title: "刷完整增强固件", done: r.fullFlashed != nil && r.scanHz != nil,
                      detail: "刷入增强固件（1 ms 扫键、有线 1000 Hz 报告、Fn 通知、扫键计数、救砖入口），刷完自动读回版本号和实际扫描率。之后请用一段时间，检查每个键、灯光、三模切换是否正常，写进测试报告。",
                      result: r.scanHz.map { String(format: "通过 · 实测扫描率 %.0f Hz", $0) },
                      action: r.fullFlashed == nil ? "刷入增强固件" : "重新刷入", enabled: !busy && r.rescueEntered != nil) { confirm = (m, 3) }
            if !r.problems.isEmpty {
                FWCard {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("出过的问题（会写进测试报告）").font(.headline)
                        ForEach(r.problems, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
        }
    }

    private func stageCard(_ n: Int, title: String, done: Bool, detail: String, result: String?, action: String,
                           enabled: Bool, run: @escaping () -> Void) -> some View {
        FWCard {
            HStack(alignment: .top, spacing: 14) {
                ZStack {
                    Circle().fill(done ? Color.green.opacity(0.15) : Color.accentColor.opacity(0.12))
                    if done { Image(systemName: "checkmark").font(.headline).foregroundStyle(.green) }
                    else { Text("\(n)").font(.headline).foregroundStyle(Color.accentColor) }
                }
                .frame(width: 38, height: 38)
                VStack(alignment: .leading, spacing: 6) {
                    Text("第 \(n) 阶段：\(title)").font(.headline)
                    Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let result { Text(result).font(.callout.weight(.medium)).foregroundStyle(.green) }
                }
                Spacer(minLength: 12)
                Button(action, action: run)
                    .buttonStyle(.borderedProminent).tint(done ? .secondary : .accentColor)
                    .disabled(!enabled)
            }
        }
    }

    private func rescueCard(_ m: ExperimentalModel, interrupted: Bool, device: FirmwareFlasher.BootDevice) -> some View {
        FWCard {
            HStack(alignment: .top, spacing: 14) {
                IconBadge(icon: "cross.case.fill", tint: .red)
                VStack(alignment: .leading, spacing: 8) {
                    Text("键盘停在刷机模式").font(.headline)
                    Text(interrupted
                         ? "上次在这台电脑上给 \(m.name) 刷机没完成。可以直接刷回原厂固件 \(m.stockVersionText)。"
                         : "这台电脑最近连的是 \(m.name)。停在刷机模式的设备只认得出产品 ID，请确认插着的就是这把，再刷回原厂固件。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if !interrupted {
                        Toggle("插着的确实是 \(m.name)", isOn: $rescueConfirmed)
                    }
                    HStack {
                        Button("刷回原厂固件（救砖）") {
                            Task { await store.flashExperimental(m, stage: .stock, rescue: true); tick += 1 }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!interrupted && !rescueConfirmed)
                        if !interrupted {
                            Button("不是这把") { FlashRecords.forgetLastConnected(); tick += 1 }
                        }
                    }
                    Text("设备：\(device.name.isEmpty ? "未命名" : device.name)（\(String(format: "%04X:%04X", device.vendorID, device.productID))）")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var progressCard: some View {
        FWCard {
            switch store.flashPhase {
            case let .done(msg):
                HStack {
                    Label(msg, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Spacer()
                    Button("好") { store.clearFlashResult(); tick += 1 }
                }
            case let .failed(msg):
                HStack(alignment: .top) {
                    Label(msg, systemImage: "xmark.octagon.fill").foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("好") { store.clearFlashResult(); tick += 1 }
                }
            case .waitingEsc:
                HStack(alignment: .top, spacing: 14) {
                    IconBadge(icon: "escape", tint: .orange)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("现在来验证救砖入口").font(.headline)
                        Text("1. 拔掉键盘的 USB 线，等 3 秒（带电池的键盘先把电源开关关掉）\n2. 按住 Esc 不放\n3. 插上 USB 线，再等 2 秒后松开 Esc")
                            .font(.callout).fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("等键盘进入刷机模式…（最多 3 分钟）").font(.caption).foregroundStyle(.secondary)
                        }
                        Button("取消") { store.cancelEscWait() }
                    }
                }
            default:
                HStack(alignment: .top, spacing: 14) {
                    IconBadge(icon: "arrow.down.circle.fill", tint: .accentColor)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(phaseText).font(.headline)
                        if case let .writing(sent, total) = store.flashPhase {
                            ProgressView(value: Double(sent), total: Double(total))
                        } else {
                            ProgressView().controlSize(.small)
                        }
                        Text("不要拔线、不要拨电源开关。").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var phaseText: String {
        switch store.flashPhase {
        case .preparing: "准备固件：取原厂固件、打补丁、核对…"
        case .enteringBoot: "让键盘进入刷机模式…"
        case .waitingBoot: "等待刷机设备出现…"
        case .writing: "写入固件…"
        case .finishing: "校验…"
        case .rebooting: "键盘重启中，等它回来…"
        default: ""
        }
    }

    private var catalogCard: some View {
        FWCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("可以测试的型号（\(catalog.models.count) 款）").font(.headline)
                Text("都和御斧 SoC 版 Y98 同一颗芯片、同一个引导程序。设备号就是原厂驱动里的型号编号，插上以后驱动自动识别。")
                    .font(.caption).foregroundStyle(.secondary)
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                    ForEach(catalog.models.sorted { $0.name < $1.name }) { m in
                        GridRow {
                            Text(m.name)
                            Text(verbatim: String(m.devID)).monospacedDigit().foregroundStyle(.secondary)
                            Text("原厂 \(m.stockVersionText)").foregroundStyle(.secondary)
                            statusBadge(m.status)
                        }
                        .font(.callout)
                    }
                }
            }
        }
    }

    private func statusBadge(_ s: ExperimentalModel.Status) -> some View {
        let tint: Color = switch s {
        case .unverified: .orange
        case .rescue: .blue
        case .verified: .green
        }
        return Text(s.title).font(.caption.weight(.medium)).foregroundStyle(tint)
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(tint.opacity(0.13), in: Capsule())
    }

    // MARK: 动作

    private func confirmText(_ m: ExperimentalModel, stage: Int) -> String {
        switch stage {
        case 1: "给 \(m.name) 刷原厂固件 \(m.stockVersionText)，大约 1 分钟。键盘设置会恢复成出厂默认。期间不要拔线、不要拨电源开关。"
        case 2: "给 \(m.name) 刷救砖入口测试版，刷完按提示拔线、按住 Esc 再插上。进得了刷机模式就自动刷回原厂。期间除了提示的那一次，不要拔线。"
        default: "给 \(m.name) 刷入增强固件（实验性）。键盘设置会恢复成出厂默认。刷完请检查每个键、灯光、三模切换，有问题可以回到第 1 阶段刷回原厂。"
        }
    }

    private func run(_ m: ExperimentalModel, stage: Int) async {
        switch stage {
        case 1:
            CommunityTests.update(m.devID) { $0.checked = .now }
            await store.flashExperimental(m, stage: .stock)
        case 2: await store.testRescueEntry(m)
        default: await store.testFullFirmware(m)
        }
        tick += 1
    }

    private func makeReport(_ m: ExperimentalModel) -> String {
        let info = Bundle.main.infoDictionary
        let driver = "\(info?["CFBundleShortVersionString"] as? String ?? "?")（build \(info?["CFBundleVersion"] as? String ?? "?")）"
        return CommunityTests.report(m, CommunityTests.record(m.devID), driver: driver,
                                     os: ProcessInfo.processInfo.operatingSystemVersionString)
    }

    private var reportSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("测试报告").font(.title3.weight(.semibold))
            Text("只有键盘型号、固件版本和测试结果，没有个人信息。把“手动检查”那几项勾上、补充说明后，点“到 GitHub 提交”会在浏览器里打开一个填好的 issue，看过再提交；没有 GitHub 账号就存成文件发给维护者。")
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                Text(report ?? "").font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Button("拷贝") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(report ?? "", forType: .string)
                    store.showToast("测试报告已拷贝")
                }
                Button("存成文件…") { exporting = true }
                if let url = CommunityTests.issueURL(report ?? "") {
                    Link("到 GitHub 提交…", destination: url)
                }
                Spacer()
                Button("关闭") { report = nil }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 640, height: 560)
        .fileExporter(isPresented: $exporting, document: ReportFile(text: report ?? ""), contentType: .plainText,
                      defaultFilename: "社区测试报告-\(store.deviceID.map(String.init) ?? "").md") { _ in }
    }

    /// 没连正常接口时找停在刷机模式的键盘
    private func watch() async {
        let pids = Array(Set(catalog.models.map(\.bootPID)))
        while !Task.isCancelled {
            let list = store.isConnected || store.isFlashing ? [] : FirmwareFlasher.bootDeviceList(pids: pids)
            if list != bootList { bootList = list; rescueConfirmed = false }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}

private struct ReportFile: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    var text: String
    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws { text = String(decoding: configuration.file.regularFileContents ?? Data(), as: UTF8.self) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: Data(text.utf8)) }
}
