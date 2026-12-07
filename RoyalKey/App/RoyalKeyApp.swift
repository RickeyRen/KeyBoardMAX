import SwiftUI
import UniformTypeIdentifiers

@main
struct RoyalKeyApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var store = KeyboardStore()
    @State private var router = Router()

    init() {
        // 带权限检查参数启动的子进程：问完就退出，不开窗口
        InputMonitoring.handleHelperArguments()
    }

    var body: some Scene {
        // 单窗口：所有窗口都对应同一把键盘，多开没有意义
        Window("KeyBoardMAX", id: "main") {
            ContentView()
                .environment(store)
                .environment(router)
                .frame(minWidth: 1040, minHeight: 700)
        }
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands { AppCommands(store: store, router: router) }
    }
}

/// 页面切换和弹窗状态，菜单命令也要能改
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// 同一个 Bundle ID 只留一个实例：两个实例会抢同一把键盘的 HID 接口（改名前装的“御斧键盘.app”和现在的
    /// KeyBoardMAX.app 也是同一个 Bundle ID）。已经有一个在跑就把它叫到前面，自己退出
    func applicationWillFinishLaunching(_ notification: Notification) {
        // 截图测试：--render-guide 输出.png [步骤] [light|dark]，离屏画引导窗口后退出（不开主窗口、不碰键盘）
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--render-guide"), i + 1 < args.count {
            MainActor.assumeIsolated {
                PermissionGuide.renderPNG(to: args[i + 1], which: i + 2 < args.count ? args[i + 2] : "welcome",
                                          appearance: i + 3 < args.count ? args[i + 3] : nil)
            }
            exit(0)
        }
        let me = ProcessInfo.processInfo.processIdentifier
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,   // 跑单元测试时的宿主
              let id = Bundle.main.bundleIdentifier,
              let other = NSRunningApplication.runningApplications(withBundleIdentifier: id).first(where: { $0.processIdentifier != me })
        else { return }
        other.activate()
        exit(0)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@MainActor
@Observable
final class Router {
    /// 开发调试：`open KeyBoardMAX.app --args -startPage 按键测试` 直接打开某一页
    var page: Page = UserDefaults.standard.string(forKey: "startPage").flatMap(Page.init(rawValue:)) ?? .lighting
    var exporting: BackupDocument?
    var importing = false
    var pendingRestore: KeyboardBackup?
}

enum Page: String, CaseIterable, Identifiable {
    case overview = "概览"
    case lighting = "灯光"
    case keys = "改键"
    case keyTest = "按键测试"
    case performance = "性能"
    case settings = "设置"
    case firmware = "固件"
    case communityTest = "社区测试"
    var id: Self { self }

    /// 侧栏里显示哪些页：社区测试只在固件页打开“实验性固件”后出现
    static var visible: [Page] {
        allCases.filter { $0 != .communityTest || UserDefaults.standard.bool(forKey: "experimentalFirmware") }
    }

    /// 不连键盘、或者连的是别家键盘也能用的页
    var worksWithoutY98: Bool { self == .firmware || self == .communityTest }

    var icon: String {
        switch self {
        case .overview: "square.grid.2x2"
        case .lighting: "sparkles"
        case .keys: "keyboard"
        case .keyTest: "hand.tap"
        case .performance: "gauge.with.dots.needle.67percent"
        case .settings: "slider.horizontal.3"
        case .firmware: "memorychip"
        case .communityTest: "testtube.2"
        }
    }

    var subtitle: String {
        switch self {
        case .overview: "设备状态和当前配置"
        case .lighting: "背光灯效、颜色和亮度"
        case .keys: "把任意键改成别的功能"
        case .keyTest: "检查每个键是否正常"
        case .performance: "扫描率、回报率和按键抖动"
        case .settings: "按键选项、回报率、休眠"
        case .firmware: "增强固件：更快的扫键和回报、救砖"
        case .communityTest: "帮别家同芯片键盘验证增强固件"
        }
    }
}

struct ContentView: View {
    @Environment(KeyboardStore.self) private var store
    @Environment(Router.self) private var router

    var body: some View {
        @Bindable var router = router
        @Bindable var im = InputMonitoring.shared
        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 280)
        } detail: {
            ZStack {
                // 固件页不连键盘也要能进（救砖、刷机过程中键盘会断开重连）
                if router.page == .firmware {
                    FirmwareView()
                } else if router.page == .communityTest {
                    CommunityTestView()
                } else if store.isConnected, store.isForeign {
                    ForeignKeyboardView()
                } else {
                switch store.status {
                case .searching: SearchingView()
                case .loading: LoadingView()
                case let .failed(msg): FailedView(message: msg)
                case .ready:
                    Group {
                        switch router.page {
                        case .overview: OverviewView()
                        case .lighting: LightingView()
                        case .keys: KeymapView()
                        case .keyTest: KeyTestView()
                        case .performance: PerformanceView()
                        case .settings: SettingsView()
                        case .firmware: FirmwareView()
                        case .communityTest: CommunityTestView()
                        }
                    }
                    .transition(.opacity)
                }
                }
            }
            .animation(.easeOut(duration: 0.18), value: router.page)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
            .navigationTitle(router.page.rawValue)
            .navigationSubtitle(store.isConnected || router.page.worksWithoutY98 ? router.page.subtitle : "")
            .toolbar { MainToolbar() }
            .overlay(alignment: .bottom) { StatusOverlay() }
        }
        .fileExporter(isPresented: Binding(get: { router.exporting != nil }, set: { if !$0 { router.exporting = nil } }),
                      document: router.exporting, contentType: .json,
                      defaultFilename: "\(store.colorway.shortName.replacingOccurrences(of: " ", with: ""))配置-\(Date.now.formatted(.iso8601.year().month().day()))") { result in
            if case .success = result { store.showToast("配置已备份") }
            router.exporting = nil
        }
        .onChange(of: im.requestedPage) { _, p in
            if let p { router.page = p; im.requestedPage = nil }
        }
        .fileImporter(isPresented: $router.importing, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                let ok = url.startAccessingSecurityScopedResource()
                defer { if ok { url.stopAccessingSecurityScopedResource() } }
                router.pendingRestore = try KeyboardBackup.decode(Data(contentsOf: url))
            } catch {
                store.lastError = "读取备份文件失败：\(error.localizedDescription)"
            }
        }
        .confirmationDialog("用这个备份覆盖键盘上的设置？", isPresented: Binding(
            get: { router.pendingRestore != nil }, set: { if !$0 { router.pendingRestore = nil } }
        ), presenting: router.pendingRestore) { b in
            Button("恢复") { Task { await store.restore(b) } }
            Button("取消", role: .cancel) {}
        } message: { b in
            Text("备份时间：\(b.date.formatted(date: .abbreviated, time: .shortened))\n会覆盖 \(b.profiles.count) 个配置档的改键、回报率、按键选项，以及灯光和休眠设置。")
        }
    }
}

// MARK: - 侧栏

private struct Sidebar: View {
    @Environment(KeyboardStore.self) private var store
    @Environment(Router.self) private var router
    @State private var renaming: UInt8?
    @State private var newName = ""
    @AppStorage("experimentalFirmware") private var experimental = false

    var body: some View {
        @Bindable var router = router
        List(selection: Binding(get: { router.page }, set: { if let p = $0 { router.page = p } })) {
            DeviceCard()
                .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 10, trailing: 4))
                .selectionDisabled()

            Section("功能") {
                let _ = experimental
                ForEach(Page.visible) { p in
                    Label(p.rawValue, systemImage: p.icon).tag(p)
                }
            }

            if store.isConnected, !store.isForeign {
                Section("配置档") {
                    let _ = store.profileNamesVersion
                    ForEach(0..<KeyboardStore.profileCount, id: \.self) { p in
                        ProfileRow(index: p, name: store.profileName(p), active: store.profile == p) {
                            Task { await store.switchProfile(p) }
                        } onRename: {
                            newName = store.profileName(p)
                            renaming = p
                        }
                        .selectionDisabled()
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .alert("重命名配置档", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("名称", text: $newName)
            Button("保存") { if let r = renaming { store.renameProfile(r, to: newName) } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("名称只保存在这台 Mac 上，用来区分不同用途（比如“办公”“游戏”）。")
        }
    }
}

private struct DeviceCard: View {
    @Environment(KeyboardStore.self) private var store

    var body: some View {
        HStack(spacing: 12) {
            // 这把键盘的缩略剪影（按它的配色画），一眼认出接的是哪一把
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(LinearGradient(colors: [Color(white: 0.34), Color(white: 0.18)], startPoint: .top, endPoint: .bottom))
                KeyboardThumbnail(colorway: store.colorway, connected: store.isConnected && (store.boardTag != nil || store.isSoC))
                    .frame(width: 38, height: 26)
            }
            .frame(width: 44, height: 44)

            VStack(alignment: .leading, spacing: 3) {
                // 认出是哪一把就显示它的型号和颜色；还没认出（旧款主板没标记过）显示通用名
                Text(store.isConnected && (store.boardTag != nil || store.isSoC) ? store.colorway.shortName : "Y98 / D98")
                    .font(.headline)
                HStack(spacing: 5) {
                    Circle().fill(statusColor).frame(width: 7, height: 7)
                    Text(statusText).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
    }

    private var statusColor: Color {
        switch store.status {
        case .ready: .green
        case .loading: .orange
        case .searching: .gray
        case .failed: .red
        }
    }

    private var statusText: String {
        switch store.status {
        case .ready:
            let link = store.viaReceiver ? "2.4G" : "USB"
            var parts = [link]
            if let b = store.battery, store.viaReceiver {
                // 充电时电量字节不更新（实测一直是 1），只显示状态
                parts.append(b.state == 1 ? "充电中" : b.state == 2 ? "已充满" : "电量 \(b.level)%")
            }
            if let v = store.firmwareVersionText { parts.append("固件 \(v)") }
            return parts.joined(separator: " · ")
        case .loading: return "正在读取…"
        case .searching: return store.receiverWaiting ? "接收器已插上，等键盘连上" : "未连接"
        case .failed: return "连接出错"
        }
    }
}

private struct ProfileRow: View {
    let index: UInt8
    let name: String
    let active: Bool
    let onSelect: () -> Void
    let onRename: () -> Void
    @Environment(KeyboardStore.self) private var store

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 8) {
                Text("\(index + 1)")
                    .font(.caption.weight(.bold).monospacedDigit())
                    .frame(width: 20, height: 20)
                    .background(active ? Color.accentColor : Color.secondary.opacity(0.2), in: RoundedRectangle(cornerRadius: 5))
                    .foregroundStyle(active ? .white : .secondary)
                Text(name).lineLimit(1)
                Spacer()
                if active { Image(systemName: "checkmark").font(.caption.weight(.semibold)).foregroundStyle(Color.accentColor) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(store.busy)
        .contextMenu { Button("重命名…", action: onRename) }
        .help(active ? "当前配置档（右键可重命名）" : "切换到这个配置档（右键可重命名）")
    }
}

// MARK: - 工具栏与状态

private struct MainToolbar: ToolbarContent {
    @Environment(KeyboardStore.self) private var store
    @Environment(Router.self) private var router

    var body: some ToolbarContent {
        // 注意：工具栏里不要放会出现/消失、宽度会变的内容（比如“正在同步…”），
        // 会触发 ToolbarItemHostingView 的约束异常直接崩溃（2026-11-29 实测）。同步状态放在底部状态条。
        ToolbarItemGroup(placement: .primaryAction) {
            Menu {
                Button("备份配置…") { Task { if let b = await store.makeBackup() { router.exporting = BackupDocument(backup: b) } } }
                Button("从备份恢复…") { router.importing = true }
            } label: {
                Label("备份", systemImage: "externaldrive")
            }
            .disabled(!store.canConfigure)
            .help("备份或恢复键盘配置")

            Button { Task { await store.reloadAll() } } label: { Label("重新读取", systemImage: "arrow.clockwise") }
                .disabled(store.busy || store.isFlashing || store.status == .searching)
                .help("从键盘重新读取所有设置（⌘R）")
        }
    }
}

private struct StatusOverlay: View {
    @Environment(KeyboardStore.self) private var store

    var body: some View {
        VStack(spacing: 8) {
            if store.busy && store.toast == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在同步到键盘…").font(.callout)
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let err = store.lastError {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    Text(err).lineLimit(3)
                    Spacer(minLength: 8)
                    Button("关闭") { store.lastError = nil }.buttonStyle(.borderless)
                }
                .padding(12)
                .frame(maxWidth: 560)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let t = store.toast {
                Label(t, systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.medium))
                    .symbolRenderingMode(.multicolor)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.bottom, 18)
        .animation(.spring(duration: 0.3), value: store.toast)
        .animation(.spring(duration: 0.3), value: store.busy)
        .animation(.spring(duration: 0.3), value: store.lastError)
    }
}

// MARK: - 空状态

private struct SearchingView: View {
    @Environment(KeyboardStore.self) private var store
    @Environment(Router.self) private var router
    @State private var pulse = false
    /// 停在刷机模式的键盘（上次刷机没完成、或者按住 Esc 插上了线）：只有固件页 / 社区测试页能救，这里要指过去
    @State private var bootDevice: FirmwareFlasher.BootDevice?

    var body: some View {
        Group {
            if let boot = bootDevice { bootMode(boot) } else { searching }
        }
        .task {
            let own = ImprovedFirmware.all.map(\.bootPID)
            let community = ExperimentalCatalog.bundled.models.map(\.bootPID)
            while !Task.isCancelled {
                let found = FirmwareFlasher.bootDeviceList(pids: Array(Set(own + community))).first
                if found != bootDevice { bootDevice = found }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private var searching: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle().stroke(Color.accentColor.opacity(0.25), lineWidth: 2)
                    .frame(width: 120, height: 120).scaleEffect(pulse ? 1.25 : 0.9).opacity(pulse ? 0 : 1)
                Image(systemName: store.receiverWaiting ? "dot.radiowaves.left.and.right" : "cable.connector.horizontal")
                    .font(.system(size: 44, weight: .light)).foregroundStyle(.secondary)
            }
            .frame(height: 140)
            Text("连接你的 ROYALAXE Y98 / D98").font(.title2.weight(.semibold))
            if store.receiverWaiting {
                Text("2.4G 接收器已经插上，但键盘还没连上它。\n把键盘拨到 2.4G 并按任意键唤醒；还是不行就用 USB 线连接、拨到有线。")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Label("有线：用 USB 线连到这台 Mac，三模开关拨到有线", systemImage: "cable.connector.horizontal")
                    Label("2.4G：插上键盘自带的接收器，开关拨到 2.4G", systemImage: "dot.radiowaves.left.and.right")
                    Label("键盘能打字、这里却显示未连接：多半在蓝牙模式。蓝牙下改不了设置，换成有线或 2.4G", systemImage: "info.circle")
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: 460, alignment: .leading)
            }
        }
        .onAppear { withAnimation(.easeOut(duration: 1.6).repeatForever(autoreverses: false)) { pulse = true } }
    }

    private func bootMode(_ boot: FirmwareFlasher.BootDevice) -> some View {
        let community = ImprovedFirmware.forBootPID(boot.productID) == nil
        return ContentUnavailableView {
            Label("键盘停在刷机模式", systemImage: "wrench.and.screwdriver")
        } description: {
            Text("这时键盘不能打字，也读不了设置。多半是上次刷机没完成，到“\(community ? "社区测试" : "固件")”页可以把固件重新刷进去。如果只是插线时不小心按住了 Esc，拔掉线再正常插上就好。")
        } actions: {
            Button(community ? "去社区测试页" : "去固件页救砖") { router.page = community ? .communityTest : .firmware }
                .buttonStyle(.borderedProminent)
        }
    }
}

private struct LoadingView: View {
    var body: some View {
        VStack(spacing: 14) {
            ProgressView().controlSize(.large)
            Text("正在读取键盘设置…").foregroundStyle(.secondary)
        }
    }
}

/// 连着的不是御斧 Y98 / D98：别的页面的设置格式对不上，不显示，指到社区测试
private struct ForeignKeyboardView: View {
    @Environment(KeyboardStore.self) private var store
    @Environment(Router.self) private var router
    @AppStorage("experimentalFirmware") private var experimental = false

    var body: some View {
        ContentUnavailableView {
            Label("这不是御斧 Y98 / D98", systemImage: "keyboard.badge.ellipsis")
        } description: {
            if let m = store.experimentalModel {
                Text("连着的是 \(m.name)（设备号 \(String(m.devID))）。它的设置格式和御斧不一样，这里不读也不改它的设置。\n它在社区测试名单里：可以帮忙在真机上验证移植过去的增强固件。"
                     + (experimental ? "" : "\n要参与，先到“固件”页打开“实验性固件（社区测试）”。"))
            } else {
                Text("连着的键盘设备号是 \(store.deviceID.map(String.init) ?? "未知")。它的设置格式和御斧不一样，这里不读也不改它的设置。")
            }
        } actions: {
            if store.experimentalModel != nil {
                Button(experimental ? "去社区测试" : "去固件页") { router.page = experimental ? .communityTest : .firmware }
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}

private struct FailedView: View {
    let message: String
    @Environment(KeyboardStore.self) private var store
    @State private var showDetail = false

    var body: some View {
        ContentUnavailableView {
            Label(store.openFailed ? "驱动打不开这把键盘" : "键盘没有回应", systemImage: "exclamationmark.triangle")
        } description: {
            VStack(spacing: 10) {
                if store.openFailed {
                    Text("多半是原厂驱动（ROYALAXE Driver）或另一个 KeyBoardMAX 正开着、占住了键盘。把它们退出，再点“重新连接”。")
                } else {
                    Text("键盘连上了，但读设置时没有回应。点“重新连接”再试一次。\n还不行：关掉键盘前面的电源开关，拔掉 USB 线等 3 秒再插回（插着线时只关开关不会断电，只拔线时电池还在供电），三模开关保持在有线。")
                }
                DisclosureGroup("详细信息", isExpanded: $showDetail) {
                    Text(message).font(.caption.monospaced()).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.caption)
                .frame(width: 300)
            }
        } actions: {
            Button("重新连接") { Task { await store.retryConnect() } }.buttonStyle(.borderedProminent)
        }
    }
}

// MARK: - 菜单

struct AppCommands: Commands {
    let store: KeyboardStore
    let router: Router

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("备份配置…") { Task { if let b = await store.makeBackup() { router.exporting = BackupDocument(backup: b) } } }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(!store.canConfigure)
            Button("从备份恢复…") { router.importing = true }
                .keyboardShortcut("o")
                .disabled(!store.canConfigure)
        }
        CommandMenu("键盘") {
            Button("重新读取") { Task { await store.reloadAll() } }
                .keyboardShortcut("r")
                .disabled(store.busy || store.isFlashing || store.status == .searching)
            Divider()
            ForEach(0..<KeyboardStore.profileCount, id: \.self) { p in
                Button("切换到\(store.profileName(p))") { Task { await store.switchProfile(p) } }
                    .keyboardShortcut(KeyEquivalent(Character("\(p + 1)")), modifiers: [.command, .option])
                    .disabled(!store.canConfigure || store.profile == UInt8(p))
            }
        }
        CommandGroup(after: .sidebar) {
            ForEach(Array(Page.visible.enumerated()), id: \.element) { i, p in
                Button(p.rawValue) { router.page = p }
                    .keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
            }
            Divider()
        }
    }
}

/// 侧边栏用的键盘缩略图：外壳 + 几排键帽 + 一点撞色，不画字
private struct KeyboardThumbnail: View {
    let colorway: KeyboardColorway
    let connected: Bool

    var body: some View {
        Canvas { ctx, size in
            let p = colorway.palette
            let caseRect = CGRect(x: 0.5, y: 4, width: size.width - 1, height: size.height - 9)
            let tone = { (c: NSColor) in Color(nsColor: connected ? c : (c.usingColorSpace(.deviceGray) ?? c)) }
            ctx.fill(Path(roundedRect: caseRect.offsetBy(dx: 0, dy: 1.5), cornerRadius: 4), with: .color(tone(p.caseBase)))
            ctx.fill(Path(roundedRect: caseRect, cornerRadius: 3), with: .color(tone(p.caseTop)))
            ctx.stroke(Path(roundedRect: caseRect, cornerRadius: 3), with: .color(.white.opacity(0.22)), lineWidth: 0.6)
            let inner = caseRect.insetBy(dx: 2, dy: 2)
            ctx.fill(Path(roundedRect: inner, cornerRadius: 2), with: .color(tone(p.plate).opacity(0.9)))
            let rows = 5, cols = 13
            let kw = inner.width / CGFloat(cols), kh = inner.height / CGFloat(rows)
            for r in 0..<rows {
                for c in 0..<cols {
                    if r == rows - 1 && (4...8).contains(c) && c != 4 { continue }      // 空格键
                    var w = kw
                    if r == rows - 1 && c == 4 { w = kw * 5 }
                    let accent = (r == 0 && c == 0) || (c == cols - 1 && r > 0) || (r == rows - 1 && c < 3)
                    let rect = CGRect(x: inner.minX + CGFloat(c) * kw + 0.4, y: inner.minY + CGFloat(r) * kh + 0.4,
                                      width: w - 0.8, height: kh - 0.8)
                    let cap = tone(accent ? p.accentCap : p.alphaCap)
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 0.6), with: .color(cap))
                    // 深色键帽加一点顶光，不然在深色底上看不出键
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 0.6), with: .color(.white.opacity(0.08)))
                }
            }
        }
        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
        .accessibilityHidden(true)
    }
}
