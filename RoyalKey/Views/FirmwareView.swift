import SwiftUI
import UniformTypeIdentifiers

/// 固件页：展示增强固件带来的提升，一键刷入（自动备份、恢复配置），键盘停在刷机模式时可以救砖。
/// 原来的离线固件文件工具放在“打开固件文件工具…”里。
struct FirmwareView: View {
    @Environment(KeyboardStore.self) private var store
    @State private var confirm: (fw: ImprovedFirmware, release: FirmwareRelease, rescue: Bool)?
    /// 停在刷机模式的设备（一台一条）
    @State private var bootList: [FirmwareFlasher.BootDevice] = []
    /// 认不准是哪把键盘时，用户勾选“确认是御斧这把”
    @State private var rescueConfirmed = false
    @State private var importStockFor: ImprovedFirmware?
    @State private var stockMessage: String?
    /// 原厂底包缓存变了（预取、导入）就加 1，让说明文字重新算
    @State private var stockTick = 0
    private var updates: FirmwareUpdates { FirmwareUpdates.shared }
    @State private var showFileTool = false
    @State private var liveScanHz: Double?
    /// 读到了几次实时扫描率：前几次的读数受命令往返时间影响偏差大，攒够了再拿去算倍数
    @State private var liveSamples = 0
    private var settledScanHz: Double? { liveSamples >= 4 ? liveScanHz : nil }
    /// 没连键盘时预览哪块主板的增强固件
    @State private var previewBoard: ImprovedFirmware.Board = .yc500
    @AppStorage("experimentalFirmware") private var experimental = false
    @State private var confirmExperimental = false
    @Environment(Router.self) private var router

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if store.flashPhase != .idle { progressCard }

                if store.isConnected {
                    if let fw = store.improvedFirmware, let release = updates.release(for: fw) {
                        let installed = (store.firmwarePatch ?? -1) >= release.version
                        GainsHero(fw: fw, version: release.version, status: patchStatus(fw, release), installed: installed,
                                  actionTitle: installed ? "重新刷入" : store.firmwarePatch == nil ? "刷入增强固件" : "升级到 \(fw.versionString(release.version))",
                                  debounce: Int(store.debounce), liveScanHz: liveScanHz,
                                  disabled: store.isFlashing || store.busy || store.viaReceiver, action: { confirm = (fw, release, false) })
                        if store.viaReceiver {
                            Label("现在经 2.4G 接收器连着，不能刷机。要刷增强固件，请插上 USB 线、把键盘拨到有线。", systemImage: "cable.connector.horizontal")
                                .font(.callout).foregroundStyle(.orange)
                        }
                        if fw.speedsUp {
                            let live = (store.firmwarePatch ?? -1) >= fw.fasterSince ? settledScanHz : nil
                            SpeedShowcase(fw: fw, debounce: Int(store.debounce), liveScanHz: live)
                            LatencyCard(fw: fw, debounce: Int(store.debounce), liveScanHz: live)
                        }
                        FeatureGrid(fw: fw)
                        changelogCard(fw, installed: store.firmwarePatch)
                    } else {
                        FWCard {
                            if let m = store.experimentalModel {
                                Label("这把是 \(m.name)（设备号 \(String(m.devID))）。它的增强固件是移植过来的，还没在真机上验证，在“社区测试”里一步步刷。",
                                      systemImage: "testtube.2").foregroundStyle(.secondary)
                            } else {
                                Label("这把键盘（设备号 \(store.deviceID.map(String.init) ?? "未知")）没有对应的增强固件。", systemImage: "questionmark.circle")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    keyboardCard
                } else if !store.isFlashing {
                    if bootList.count > 1 {
                        multipleBootCard
                    } else if let dev = bootList.first, let id = FlashRecords.identify(bootPID: dev.productID),
                              let release = updates.release(for: .of(id.board)) {
                        rescueCard(.of(id.board), release: release, identity: id, device: dev)
                    } else {
                        if let dev = bootList.first, let id = FlashRecords.experimentalIdentity(bootPID: dev.productID) {
                            FWCard {
                                Label("键盘停在刷机模式。这台电脑最近连的是社区测试的 \(id.model.name)，请到“社区测试”页救砖（刷回它的原厂固件）。",
                                      systemImage: "cross.case").foregroundStyle(.orange)
                            }
                        }
                        disconnectedCard
                        previewGains
                    }
                }

                experimentalCard

                HStack(spacing: 10) {
                    Button("打开固件文件工具…") { showFileTool = true }
                    Text("离线查看原厂固件包、改出厂默认值并导出给原厂驱动用，不会往键盘写东西。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(24)
            .frame(maxWidth: 1100)
            .frame(maxWidth: .infinity)
        }
        .task { await watch() }
        .task {
            await updates.checkIfDue()
            // 先把原厂底包缓存好：以后键盘停在刷机模式、电脑又没网时也能救砖
            if let fw = store.improvedFirmware, (try? await StockFirmware.load(fw)) != nil { stockTick += 1 }
        }
        .fileImporter(isPresented: Binding(get: { importStockFor != nil }, set: { if !$0 { importStockFor = nil } }),
                      allowedContentTypes: [.data]) { result in
            guard let fw = importStockFor else { return }
            do {
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                try StockFirmware.importFile(url, for: fw)
                stockMessage = "已导入原厂固件 \(fw.stockName)"
                stockTick += 1
            } catch {
                stockMessage = "这个文件不是 \(fw.title)的原厂固件 \(fw.stockName)：\(error.localizedDescription)"
            }
        }
        .sheet(isPresented: $showFileTool) {
            VStack(spacing: 0) {
                FirmwareFileToolView().frame(minWidth: 640, minHeight: 560)
                Divider()
                HStack { Spacer(); Button("关闭") { showFileTool = false }.keyboardShortcut(.cancelAction) }.padding(12)
            }
        }
        .alert(confirm?.rescue == true ? "救砖：刷入增强固件？" : "刷入增强固件？",
               isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
               presenting: confirm) { c in
            Button("取消", role: .cancel) {}
            Button(c.rescue ? "开始救砖" : "开始刷机") {
                Task { await store.flashImproved(c.fw, release: c.release, rescue: c.rescue) }
            }
        } message: { c in
            let ver = c.fw.versionString(c.release.version)
            Text(c.rescue
                 ? "键盘现在停在刷机模式，会直接写入\(c.fw.title)的增强固件 \(ver)，大约 1 分钟。键盘里的设置会变成默认值。期间不要拔线。"
                 : "将写入\(c.fw.title)的增强固件 \(ver)（这把键盘：设备号 \(store.deviceID.map(String.init) ?? "—")，已核对主板）。大约 1 分钟。键盘会先重启进刷机模式，写完再自己重启。\n刷机会把键盘里的设置恢复成默认值：驱动会先自动备份全部配置（同时存一份文件），刷完自动恢复。\n期间不要拔线、不要拨电源开关。"
                   + ((store.firmwarePatch ?? 0) > c.release.version ? "\n\n注意：键盘上现在的 \(store.firmwareVersionText ?? "") 比要刷的 \(ver) 新，这是降级。" : "")
                   + (store.firmwarePatch == nil ? "\n\n这把键盘还是原厂固件，里面没有 Esc 救砖入口：这一次请特别注意别断电。刷完以后的增强固件就带救砖入口了。" : "")
                   + (StockFirmware.cached(c.fw) == nil ? "\n\n会先从原厂服务器下载原厂固件 \(c.fw.stockName)（约 50–90 KB），在本机打上增强补丁、核对无误后再刷。" : ""))
        }
    }

    // MARK: 状态

    private func patchStatus(_ fw: ImprovedFirmware, _ release: FirmwareRelease) -> (text: String, good: Bool?) {
        switch store.firmwarePatch {
        case nil: return ("当前是原厂 \(store.firmwareVersionText ?? fw.baseVersion)", false)   // 粉色 Y98 原厂是 4.07，不一定是增强固件的底子 4.10
        case 0: return ("当前是早期增强版", false)
        case let v?:
            if v == release.version { return ("已是最新", true) }
            return v < release.version ? ("当前 \(store.firmwareVersionText ?? "") · 有更新", false) : ("当前 \(store.firmwareVersionText ?? "") · 比可用的新", true)
        }
    }

    // MARK: 更新日志

    private func changelogCard(_ fw: ImprovedFirmware, installed: Int?) -> some View {
        let log = updates.changelog(for: fw)
        let latest = updates.release(for: fw)?.version ?? 0
        return FWCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    SectionTitle("更新日志")
                    Spacer()
                    updateStatus
                    Button(updates.checking ? "检查中…" : "检查更新") { Task { await updates.check() } }
                        .disabled(updates.checking || !updates.onlineEnabled)
                }
                if let blocked = updates.blockedRelease(for: fw) {
                    Label("有新的增强固件 \(fw.versionString(blocked.version))，需要先更新驱动才能刷。", systemImage: "arrow.down.app")
                        .font(.callout).foregroundStyle(.orange)
                }
                ForEach(log) { e in
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(fw.versionString(e.version)).font(.body.weight(.semibold).monospacedDigit())
                            Text(e.date).font(.caption).foregroundStyle(.secondary)
                            if e.version == installed {
                                Text("键盘上").font(.caption2.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Color.green.opacity(0.18), in: Capsule()).foregroundStyle(.green)
                            } else if e.version > (installed ?? 0), e.version <= latest {
                                Text("新").font(.caption2.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Color.accentColor.opacity(0.18), in: Capsule()).foregroundStyle(Color.accentColor)
                            }
                        }
                        .frame(width: 92, alignment: .leading)
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(e.notes, id: \.self) { n in
                                Text("· " + n).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .font(.callout)
                    }
                    if e.id != log.last?.id { Divider() }
                }
                HStack(spacing: 10) {
                    Text(stockTick >= 0 && StockFirmware.cached(fw) != nil
                         ? "原厂底包 \(fw.stockName) 已在本机，没网也能刷、能救砖。"
                         : "刷机时会从原厂服务器下载原厂底包 \(fw.stockName)，在本机打上增强补丁。")
                    Button("手动导入原厂固件…") { importStockFor = fw }.buttonStyle(.link)
                }
                .font(.caption).foregroundStyle(.secondary)
                if let m = stockMessage { Text(m).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }

    @ViewBuilder private var updateStatus: some View {
        Group {
            if !updates.onlineEnabled {
                Text("在线更新未启用")
            } else if let e = updates.lastError {
                Text(e).lineLimit(1).help(e)
            } else if let d = updates.lastCheck {
                Text("上次检查 \(d.formatted(.relative(presentation: .named)))")
            }
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    private var keyboardCard: some View {
        FWCard {
            VStack(alignment: .leading, spacing: 14) {
                SectionTitle("这把键盘")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 12)], alignment: .leading, spacing: 12) {
                    fact("键盘", store.colorway.shortName)
                    fact("主板", store.improvedFirmware?.title ?? "未知")
                    fact("固件版本", store.firmwareVersionText ?? "—")
                    fact("设备号", store.deviceID.map(String.init) ?? "—")
                    fact("类型", store.firmwarePatch.map { $0 == 0 ? "早期增强固件" : "增强固件" } ?? "原厂固件")
                }
            }
        }
    }

    private func fact(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.body.weight(.medium)).lineLimit(1)
        }
    }

    private var disconnectedCard: some View {
        FWCard {
            HStack(alignment: .top, spacing: 14) {
                IconBadge(icon: "cable.connector.slash", tint: .secondary)
                VStack(alignment: .leading, spacing: 6) {
                    Text("没有连接键盘").font(.title3.weight(.semibold))
                    Text("用 USB 线连上键盘后，这里会显示增强固件能带来的提升，并可以一键刷入。")
                        .foregroundStyle(.secondary)
                    Text("键盘刷坏了、插上没反应：先关掉键盘的电源开关，拔掉 USB 线等 3 秒；按住 Esc 不放插上线，2 秒后松开。进入刷机模式后这里会出现“救砖”。（只有刷过增强固件的键盘有这个入口，原厂固件没有。）")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// 没连键盘：可以切换两种主板，看增强固件能带来什么
    @ViewBuilder private var previewGains: some View {
        let fw = previewBoard == .yc500 ? ImprovedFirmware.yc500 : ImprovedFirmware.yc400
        Picker("主板", selection: $previewBoard) {
            Text("SoC 主板（黄色 Y98）").tag(ImprovedFirmware.Board.yc500)
            Text("旧款主板（粉色 Y98、白色 / 黑色 D98）").tag(ImprovedFirmware.Board.yc400)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        GainsHero(fw: fw, version: updates.release(for: fw)?.version ?? 0, status: ("预览", nil), installed: false, actionTitle: "",
                  debounce: 1, liveScanHz: nil, disabled: true, action: nil)
            .animation(.spring(response: 0.6, dampingFraction: 0.85), value: previewBoard)
        if fw.speedsUp {
            SpeedShowcase(fw: fw, debounce: 1, liveScanHz: nil)
                .id(previewBoard)
            LatencyCard(fw: fw, debounce: 1)
                .animation(.spring(response: 0.6, dampingFraction: 0.85), value: previewBoard)
        }
        FeatureGrid(fw: fw)
        changelogCard(fw, installed: nil)
    }

    private func rescueCard(_ fw: ImprovedFirmware, release: FirmwareRelease, identity: FlashRecords.Identity,
                            device: FirmwareFlasher.BootDevice) -> some View {
        FWCard {
            HStack(alignment: .top, spacing: 14) {
                IconBadge(icon: "exclamationmark.triangle.fill", tint: .orange)
                VStack(alignment: .leading, spacing: 8) {
                    Text("键盘停在刷机模式").font(.title3.weight(.semibold))
                    Text(rescueReason(fw, identity)).foregroundStyle(identity.needsConfirmation ? .orange : .secondary)
                    Text(String(format: "刷机设备：%@（%04X:%04X）", device.name.isEmpty ? "无名称" : device.name, device.vendorID, device.productID))
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                    if identity.needsConfirmation {
                        Toggle("我确认停在刷机模式的是 ROYALAXE 御斧\(fw.board == .yc500 ? " Y98（SoC 主板）" : " Y98 / D98（旧款主板）")，电脑上没插别的同品牌键盘",
                               isOn: $rescueConfirmed)
                            .toggleStyle(.checkbox)
                    }
                    Text("键盘现在没有正常的配置接口，没法备份，刷完后设置是默认值。之前在这一页刷过机的话，刷完后点工具栏「备份 → 从备份恢复…」（⌘O），选刷机前自动存的备份。")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("在访达中显示刷机前备份") { KeyboardStore.revealFlashBackups() }
                        .buttonStyle(.link).font(.callout)
                }
                Spacer()
                Button("救砖：刷入 \(fw.versionString(release.version))") { confirm = (fw, release, true) }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(store.isFlashing || (identity.needsConfirmation && !rescueConfirmed))
            }
        }
    }

    private func rescueReason(_ fw: ImprovedFirmware, _ id: FlashRecords.Identity) -> String {
        let f = DateFormatter()
        f.dateFormat = "M 月 d 日 HH:mm"
        switch id {
        case let .interrupted(_, r):
            return "认出是\(fw.title)：\(f.string(from: r.date)) 在这台电脑上刷到一半的就是它。"
        case let .remembered(_, r):
            return "认出是\(fw.title)：这台电脑最近一次连的是这块主板（设备号 \(r.deviceID.map(String.init) ?? "—")，\(f.string(from: r.date))），刷机设备的产品 ID 也对得上。"
        case .unverified:
            return "按产品 ID 看像是\(fw.title)，但这台电脑没连过这块主板。同一个刷机芯片别家键盘也在用，刷错会让那把键盘没法用：请确认后再刷。"
        }
    }

    private var multipleBootCard: some View {
        FWCard {
            Label("同时插着 \(bootList.count) 个刷机模式的设备，分不清该刷哪一个。请拔掉其他的，只留要救的这把键盘。", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        }
    }

    // MARK: 刷机进度

    private var progressCard: some View {
        FWCard {
            switch store.flashPhase {
            case let .done(msg):
                HStack(spacing: 14) {
                    IconBadge(icon: "checkmark.seal.fill", tint: .green)
                    Text(msg).font(.headline)
                    Spacer()
                    Button("好") { store.clearFlashResult() }
                }
            case let .failed(msg):
                HStack(alignment: .top, spacing: 14) {
                    IconBadge(icon: "xmark.octagon.fill", tint: .red)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(msg).textSelection(.enabled)
                        if let url = store.lastFlashBackup {
                            Button("在访达中显示刷机前的备份") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        }
                    }
                    Spacer()
                    Button("好") { store.clearFlashResult() }
                }
            default:
                HStack(alignment: .top, spacing: 14) {
                    IconBadge(icon: "arrow.down.circle.fill", tint: .accentColor)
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
                }
            }
        }
    }

    /// 实验性固件（社区测试）开关：默认关；打开前讲清风险
    private var experimentalCard: some View {
        FWCard {
            HStack(alignment: .top, spacing: 14) {
                IconBadge(icon: "testtube.2", tint: .purple)
                VStack(alignment: .leading, spacing: 6) {
                    Text("实验性固件（社区测试）").font(.headline)
                    Text("增强固件已经移植到 \(ExperimentalCatalog.bundled.models.count) 款别家同芯片键盘，但只在仿真里验证过。手上有这些键盘、愿意帮忙在真机上验证的，可以打开它，侧栏会多出“社区测试”页。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Toggle("实验性固件（社区测试）", isOn: Binding(get: { experimental }, set: { on in
                    if on { confirmExperimental = true } else { experimental = false; if router.page == .communityTest { router.page = .firmware } }
                }))
                .toggleStyle(.switch).labelsHidden()
            }
        }
        .alert("打开实验性固件？", isPresented: $confirmExperimental) {
            Button("取消", role: .cancel) {}
            Button("我了解风险，打开") { experimental = true }
        } message: {
            Text("这些固件没有在真机上验证过，可能让键盘不能正常工作，严重时要靠救砖入口才能救回来。刷第三方固件会失去原厂保修。社区测试页会一步步来：先证明刷机通路和救砖入口可用，再刷完整固件。")
        }
    }

    /// 不写“几/几”：救砖不走备份和恢复，社区测试的几个阶段步骤也不一样，固定编号会对不上、看着像卡住
    private var phaseText: String {
        switch store.flashPhase {
        case .preparing: "准备固件：取原厂底包、打补丁、核对…"
        case .backingUp: "备份当前配置…"
        case .enteringBoot: "让键盘进入刷机模式…"
        case .waitingBoot: "等待刷机设备出现…"
        case .writing: "写入固件…"
        case .finishing: "校验写入的固件…"
        case .rebooting: "键盘重启中，等它回来…"
        case .restoring: "恢复原来的配置…"
        default: ""
        }
    }

    /// 每秒一次：没连着正常接口时找停在刷机模式的键盘；连着且固件有扫键计数时读实时扫描率
    private func watch() async {
        let pids = ImprovedFirmware.all.map(\.bootPID)
        var last: (count: UInt32, time: TimeInterval)?
        while !Task.isCancelled {
            if store.isConnected || store.isFlashing {
                bootList = []
            } else {
                let list = FirmwareFlasher.bootDeviceList(pids: pids)
                if list != bootList { bootList = list; rescueConfirmed = false }
            }
            if store.isConnected, !store.isFlashing, store.firmwarePatch != nil, let c = await store.readScanCount() {
                let now = ProcessInfo.processInfo.systemUptime
                if let l = last, now - l.time > 0.3, now - l.time < 3 {
                    let hz = Double(c &- l.count) / (now - l.time)
                    if hz < 10_000 { liveScanHz = liveScanHz.map { $0 * 0.5 + hz * 0.5 } ?? hz; liveSamples += 1 }
                }
                last = (c, now)
            } else {
                last = nil
                if !store.isConnected { liveScanHz = nil; liveSamples = 0 }
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}

// MARK: - 视觉组件

private enum Gain {
    static let tint = Color(red: 0.20, green: 0.60, blue: 1.0)
    static let gradient = LinearGradient(colors: [Color(red: 0.26, green: 0.50, blue: 1.0), Color(red: 0.18, green: 0.80, blue: 0.80)],
                                         startPoint: .leading, endPoint: .trailing)
    static let stock = Color.primary.opacity(0.22)
}

struct FWCard<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        content
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color(nsColor: .separatorColor).opacity(0.6)))
    }
}

struct IconBadge: View {
    let icon: String
    let tint: Color
    var body: some View {
        Image(systemName: icon)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 38, height: 38)
            .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// 顶部大卡片：版本、状态、三项核心指标的原厂 / 改进对比
private struct GainsHero: View {
    let fw: ImprovedFirmware
    let version: Int
    let status: (text: String, good: Bool?)
    let installed: Bool
    let actionTitle: String
    let debounce: Int
    let liveScanHz: Double?
    let disabled: Bool
    /// nil = 预览（没连键盘），不显示刷机按钮
    let action: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .center, spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 13).fill(Gain.gradient)
                    Image(systemName: "bolt.fill").font(.system(size: 22, weight: .bold)).foregroundStyle(.white)
                }
                .frame(width: 50, height: 50)
                .shadow(color: Gain.tint.opacity(0.45), radius: 12, y: 4)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 10) {
                        (Text(ImprovedFirmware.name).font(.system(size: 26, weight: .bold, design: .rounded))
                         + Text("  \(fw.versionString(version))").font(.system(size: 22, weight: .semibold, design: .rounded)).foregroundColor(.secondary))
                        StatusPill(text: status.text, good: status.good)
                    }
                    Text(!fw.speedsUp ? "\(fw.title) · 基于原厂 \(fw.baseVersion)" : installed || action == nil ? "\(fw.title) · 基于原厂 \(fw.baseVersion)，和原厂相比" : "\(fw.title) · 基于原厂 \(fw.baseVersion)，这把键盘刷入后能获得")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                if let action {
                    Button(actionTitle, action: action)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(disabled)
                }
            }

            // 提速的主板：数字交给下面的展示区，这里只放标题、状态和刷机按钮
            if !fw.speedsUp {
                NoSpeedupCard(fw: fw, live: installed ? liveScanHz : nil)
            }
        }
        .padding(22)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 18).fill(.background.secondary)
                RoundedRectangle(cornerRadius: 18)
                    .fill(LinearGradient(colors: [Gain.tint.opacity(0.16), Color(red: 0.18, green: 0.80, blue: 0.80).opacity(0.05), .clear],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Gain.tint.opacity(0.28)))
    }
}

/// 苹果产品页风格的提速展示：一句大标题 + 三个渐变大倍数，下面写清楚从多少到多少。倍数都由实测时序算出。
private struct SpeedShowcase: View {
    let fw: ImprovedFirmware
    let debounce: Int
    /// 这把键盘已经刷了增强固件时，用它的实时扫描率（每把键盘灯效不同，实测会有差别）
    let liveScanHz: Double?
    @State private var shown = false
    /// 实时读数每 0.5 秒变一次，展示区只取一次（第一次读到后固定），数字不跳
    @State private var frozenLive: Double?

    private var improved: ImprovedFirmware.Timing {
        guard let hz = frozenLive else { return fw.improved }
        return .init(scanMs: 1000 / hz, reportMs: 1000 / hz)
    }

    private func total(_ t: ImprovedFirmware.Timing) -> Double {
        let l = t.latency(debounce: debounce)
        return l.scan + l.debounce + l.report + l.usb
    }

    private var scanFactor: Double { improved.scanHz / fw.stock.scanHz }

    private static func times(_ f: Double) -> String {
        abs(f - f.rounded()) < 0.05 ? "\(Int(f.rounded()))" : String(format: "%.1f", f)
    }

    private var headline: String {
        let f = scanFactor
        if abs(f - 2) < 0.1 { return "快一倍。" }
        if f >= 5, f.rounded() > f { return "快近 \(Int(f.rounded())) 倍。" }
        return "快 \(Self.times(f)) 倍。"
    }

    private var tagline: String {
        let stock = Int(fw.stock.scanHz.rounded()), now = Int(improved.scanHz.rounded())
        return "同一块主板，同一套灯效。原厂每秒扫键 \(stock) 次，增强固件每秒 \(now) 次。按下去，就到了。"
    }

    private struct Stat: Identifiable {
        let factor: Double
        let title: String
        let from: String
        let to: String
        var id: String { title }
    }

    private var stats: [Stat] {
        let ls = total(fw.stock), li = total(improved)
        return [
            Stat(factor: scanFactor, title: "扫描速度",
                 from: "\(Int(fw.stock.scanHz.rounded()))", to: "\(Int(improved.scanHz.rounded())) Hz"),
            Stat(factor: improved.reportHz / fw.stock.reportHz, title: "有线回报率",
                 from: "\(Int(fw.stock.reportHz.rounded()))", to: "\(Int(improved.reportHz.rounded())) Hz"),
            Stat(factor: ls / li, title: "按键响应",
                 from: String(format: "%.1f", ls), to: String(format: "%.1f ms", li)),
        ]
    }

    var body: some View {
        VStack(spacing: 30) {
            VStack(spacing: 12) {
                Text("增强固件")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Gain.gradient)
                Text(headline)
                    .font(.system(size: 56, weight: .bold))
                    .foregroundStyle(.white)
                Text(tagline)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.62))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 560)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .opacity(shown ? 1 : 0)
            .offset(y: shown ? 0 : 14)

            HStack(alignment: .top, spacing: 0) {
                ForEach(Array(stats.enumerated()), id: \.element.id) { i, st in
                    if i > 0 {
                        Rectangle().fill(Color.white.opacity(0.12)).frame(width: 1, height: 96).padding(.top, 8)
                    }
                    VStack(spacing: 6) {
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text(Self.times(st.factor)).font(.system(size: 64, weight: .bold, design: .rounded))
                            Text("×").font(.system(size: 36, weight: .bold, design: .rounded))
                        }
                        .monospacedDigit()
                        .foregroundStyle(Gain.gradient)
                        Text(st.title).font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                        Text("\(st.from) → \(st.to)")
                            .font(.system(size: 13, weight: .medium)).monospacedDigit()
                            .foregroundStyle(Color.white.opacity(0.5))
                    }
                    .frame(maxWidth: .infinity)
                    .opacity(shown ? 1 : 0)
                    .offset(y: shown ? 0 : 18)
                    .animation(.spring(response: 0.8, dampingFraction: 0.85).delay(0.15 + Double(i) * 0.1), value: shown)
                }
            }

            Text(frozenLive != nil ? "扫描速度为这把键盘的实时读数；按键响应按扫描、去抖和 USB 轮询估算。"
                 : fw.measured ? "扫描速度和回报率为真机实测；按键响应按扫描、去抖和 USB 轮询估算。" : "数据按固件时序估算。")
                .font(.caption)
                .foregroundStyle(Color.white.opacity(0.36))
        }
        .padding(.vertical, 44)
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 22).fill(Color.black)
                RoundedRectangle(cornerRadius: 22)
                    .fill(RadialGradient(colors: [Gain.tint.opacity(0.28), .clear], center: .top, startRadius: 0, endRadius: 420))
            }
        }
        .environment(\.colorScheme, .dark)
        .onAppear {
            frozenLive = liveScanHz
            withAnimation(.easeOut(duration: 0.7)) { shown = true }
        }
        .onChange(of: liveScanHz) { _, v in
            if frozenLive == nil, let v { withAnimation(.easeOut(duration: 0.5)) { frozenLive = v } }
        }
    }
}

/// 不提速的主板：如实给出实测扫描率和原因
private struct NoSpeedupCard: View {
    let fw: ImprovedFirmware
    let live: Double?

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Label("扫描率", systemImage: "waveform.path.ecg").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(String(format: "%.0f", live ?? fw.stock.scanHz))
                        .font(.system(size: 36, weight: .bold, design: .rounded)).monospacedDigit()
                        .contentTransition(.numericText())
                    Text("Hz").font(.title3.weight(.semibold)).foregroundStyle(.secondary)
                }
                HStack(spacing: 6) {
                    Circle().fill(Color.green).frame(width: 6, height: 6)
                    Text(live != nil ? "实时读取" : "真机实测").font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(width: 150, alignment: .leading)
            VStack(alignment: .leading, spacing: 6) {
                Text("这版保持原厂速度").font(.headline)
                Text("旧款主板每扫一次键，固件要先把 18 列灯光逐位送给灯驱芯片，实测一轮约 \(String(format: "%.1f", fw.stock.scanMs)) ms。缩短定时器最多到约 195 Hz，灯效还会跟着变快；要明显提速得重写送灯光数据的代码。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.06)))
        .animation(.easeOut(duration: 0.4), value: live)
    }
}

private struct StatusPill: View {
    let text: String
    /// true 绿、false 橙、nil 灰（预览）
    let good: Bool?
    private var color: Color { good.map { $0 ? Color.green : .orange } ?? .secondary }
    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(color.opacity(0.14), in: Capsule())
        .foregroundStyle(color)
    }
}

/// 一次按键要等多久：把平均延迟拆成几段，原厂和改进各一条
private struct LatencyCard: View {
    let fw: ImprovedFirmware
    let debounce: Int
    /// 这把键盘的实时扫描率（和上面展示区用同一个数，两边对得上）
    var liveScanHz: Double? = nil
    @State private var shown = false

    private struct Segment: Identifiable {
        let name: String
        let ms: Double
        let color: Color
        var id: String { name }
    }

    private static let colors: [String: Color] = [
        "等到下一次扫描": Color(red: 0.30, green: 0.55, blue: 1.0),
        "去抖确认": Color(red: 0.62, green: 0.45, blue: 0.98),
        "等处理生成报告": Color(red: 1.0, green: 0.62, blue: 0.25),
        "USB 轮询": Color(red: 0.20, green: 0.78, blue: 0.75),
    ]

    private func segments(_ t: ImprovedFirmware.Timing) -> [Segment] {
        let l = t.latency(debounce: debounce)
        return [("等到下一次扫描", l.scan), ("去抖确认", l.debounce), ("等处理生成报告", l.report), ("USB 轮询", l.usb)]
            .filter { $0.1 > 0.001 }
            .map { Segment(name: $0.0, ms: $0.1, color: Self.colors[$0.0]!) }
    }

    var body: some View {
        let a = segments(fw.stock), b = segments(liveScanHz.map { .init(scanMs: 1000 / $0, reportMs: 1000 / $0) } ?? fw.improved)
        let ta = a.reduce(0) { $0 + $1.ms }, tb = b.reduce(0) { $0 + $1.ms }
        FWCard {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline) {
                    SectionTitle("一次按键要等多久", detail: "平均值 · 按现在的去抖 \(debounce) 次扫描算")
                    Text("快 \(String(format: "%.1f", ta - tb)) ms")
                        .font(.system(.headline, design: .rounded).weight(.bold))
                        .foregroundStyle(Gain.gradient)
                }
                row("原厂", a, total: ta, scale: ta)
                row("改进", b, total: tb, scale: ta)
                HStack(spacing: 16) {
                    ForEach(a) { s in
                        HStack(spacing: 5) {
                            RoundedRectangle(cornerRadius: 2).fill(s.color).frame(width: 10, height: 10)
                            Text(s.name).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Text("扫键越快，“等到下一次扫描”和“去抖确认”两段就越短；去抖次数是按扫描次数算的，扫得快了同样的次数用时也更短。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear { withAnimation(.spring(response: 1.0, dampingFraction: 0.85).delay(0.25)) { shown = true } }
    }

    private func row(_ label: String, _ segs: [Segment], total: Double, scale: Double) -> some View {
        HStack(spacing: 12) {
            Text(label).font(.callout.weight(.medium)).frame(width: 34, alignment: .leading)
            GeometryReader { g in
                HStack(spacing: 2) {
                    ForEach(segs) { s in
                        let w = (g.size.width - CGFloat(segs.count - 1) * 2) * s.ms / scale * (shown ? 1 : 0.02)
                        RoundedRectangle(cornerRadius: 5)
                            .fill(s.color.gradient)
                            .frame(width: max(4, w))
                            .overlay {
                                if w > 44 {
                                    Text(String(format: "%.1f", s.ms)).font(.caption2.weight(.semibold)).monospacedDigit().foregroundStyle(.white)
                                }
                            }
                    }
                }
            }
            .frame(height: 24)
            Text(String(format: "%.1f ms", total))
                .font(.system(.callout, design: .rounded).weight(.semibold)).monospacedDigit()
                .frame(width: 64, alignment: .trailing)
        }
    }
}

/// 除了性能，增强固件还多了哪些功能
private struct FeatureGrid: View {
    let fw: ImprovedFirmware
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle("还多了这些")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 230), spacing: 14)], spacing: 14) {
                ForEach(fw.features) { f in
                    HStack(alignment: .top, spacing: 12) {
                        IconBadge(icon: f.icon, tint: Gain.tint)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(f.title).font(.body.weight(.semibold))
                            Text(f.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, minHeight: 78, alignment: .topLeading)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color(nsColor: .separatorColor).opacity(0.6)))
                }
            }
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
                Text("导出的是跟原厂下载格式一样的压缩包，给原厂驱动用。驱动自己只刷内置的增强固件。")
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
