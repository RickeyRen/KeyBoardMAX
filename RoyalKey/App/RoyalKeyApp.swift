import SwiftUI

@main
struct RoyalKeyApp: App {
    @State private var store = KeyboardStore()

    var body: some Scene {
        WindowGroup("御斧键盘") {
            ContentView()
                .environment(store)
                .frame(minWidth: 980, minHeight: 640)
        }
        .windowResizability(.contentMinSize)
    }
}

enum Page: String, CaseIterable, Identifiable {
    case overview = "概览"
    case lighting = "灯光"
    case keys = "改键"
    case settings = "键盘设置"
    var id: Self { self }

    var icon: String {
        switch self {
        case .overview: "keyboard"
        case .lighting: "lightbulb.max"
        case .keys: "keyboard.badge.ellipsis"
        case .settings: "gearshape"
        }
    }
}

struct ContentView: View {
    @Environment(KeyboardStore.self) private var store
    @State private var section: Page = .lighting

    var body: some View {
        NavigationSplitView {
            List(Page.allCases, selection: $section) { s in
                Label(s.rawValue, systemImage: s.icon).tag(s)
            }
            .navigationSplitViewColumnWidth(min: 160, ideal: 180)
        } detail: {
            Group {
                switch store.status {
                case .searching:
                    ContentUnavailableView("没有找到键盘", systemImage: "cable.connector",
                                           description: Text("请用 USB 线连接 ROYALAXE Y98。\n2.4G 和蓝牙模式暂不支持配置。"))
                case .loading:
                    ProgressView("正在读取键盘设置…")
                case let .failed(msg):
                    ContentUnavailableView {
                        Label("读取失败", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(msg)
                    } actions: {
                        Button("重试") { Task { await store.reloadAll() } }
                    }
                case .ready:
                    switch section {
                    case .overview: OverviewView()
                    case .lighting: LightingView()
                    case .keys: KeymapView()
                    case .settings: SettingsView()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar { MainToolbar() }
            .overlay(alignment: .bottom) { ErrorBanner() }
        }
    }
}

private struct MainToolbar: ToolbarContent {
    @Environment(KeyboardStore.self) private var store

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            if store.busy { ProgressView().controlSize(.small) }
        }
        ToolbarItem {
            Picker("配置档", selection: Binding(
                get: { store.profile },
                set: { p in Task { await store.switchProfile(p) } }
            )) {
                ForEach(0..<KeyboardStore.profileCount, id: \.self) { Text("配置档 \($0 + 1)").tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(store.status != .ready || store.busy)
            .help("键盘里保存了 \(KeyboardStore.profileCount) 套独立的设置")
        }
        ToolbarItem {
            Button { Task { await store.reloadAll() } } label: { Label("重新读取", systemImage: "arrow.clockwise") }
                .disabled(store.busy)
        }
    }
}

private struct ErrorBanner: View {
    @Environment(KeyboardStore.self) private var store

    var body: some View {
        if let err = store.lastError {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                Text(err)
                Spacer()
                Button("关闭") { store.lastError = nil }.buttonStyle(.borderless)
            }
            .padding(10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .padding()
        }
    }
}
