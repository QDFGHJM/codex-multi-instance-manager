import AppKit
import SwiftUI

enum AppearancePreference: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        }
    }

    var symbol: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max"
        case .dark: "moon"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

enum Palette {
    static let background = adaptive(dark: 0x111216, light: 0xF5F5F7)
    static let rail = adaptive(dark: 0x17181D, light: 0xF0F0F3)
    static let panel = adaptive(dark: 0x1D1E24, light: 0xFFFFFF)
    static let inset = adaptive(dark: 0x16171C, light: 0xF5F5F7)
    static let line = adaptive(dark: 0x303139, light: 0xD8D9DF)
    static let muted = adaptive(dark: 0xA1A3AD, light: 0x555864)
    static let dim = adaptive(dark: 0x747782, light: 0x777B86)
    static let accent = adaptive(dark: 0x9AA4FF, light: 0x515BD6)
    static let button = adaptive(dark: 0x5965E9, light: 0x515BD6)
    static let mint = adaptive(dark: 0x55D9AA, light: 0x16845E)
    static let danger = adaptive(dark: 0xFF7773, light: 0xC83237)

    private static func adaptive(dark: UInt32, light: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil, dynamicProvider: { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(hex: isDark ? dark : light)
        }))
    }
}

private extension NSColor {
    convenience init(hex: UInt32) {
        self.init(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}

@main
struct CodexManagerApp: App {
    @StateObject private var model = ManagerViewModel()

    var body: some Scene {
        Window("Codex 多开管理器", id: "main") {
            WorkspaceView(model: model)
                .frame(minWidth: 980, minHeight: 680)
        }
        .defaultSize(width: 1180, height: 780)
        .windowToolbarStyle(.unifiedCompact)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("新建实例") { model.editor = .instance(nil) }
                    .keyboardShortcut("n")
                Button("导入供应商…") { model.chooseImport() }
                    .keyboardShortcut("i")
            }
        }
    }
}

struct WorkspaceView: View {
    @ObservedObject var model: ManagerViewModel
    @AppStorage("appearanceMode") private var appearanceMode = AppearancePreference.system.rawValue

    private var appearance: AppearancePreference {
        AppearancePreference(rawValue: appearanceMode) ?? .system
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 190, ideal: 218, max: 250)
        } detail: {
            detail
        }
        .navigationSplitViewStyle(.balanced)
        .background(Palette.background)
        .tint(Palette.accent)
        .preferredColorScheme(appearance.colorScheme)
        .sheet(item: $model.editor) { editor in
            switch editor {
            case .instance(let existing): InstanceEditor(model: model, existing: existing)
            case .provider(let existing): ProviderEditor(model: model, existing: existing)
            case .importProviders(let imports): ImportReview(model: model, imports: imports)
            }
        }
        .alert(item: $model.alert) { alert in
            if let action = alert.action {
                Alert(title: Text(alert.title), message: Text(alert.message),
                      primaryButton: .destructive(Text(alert.button), action: action),
                      secondaryButton: .cancel(Text("取消")))
            } else {
                Alert(title: Text(alert.title), message: Text(alert.message), dismissButton: .default(Text("好")))
            }
        }
        .task {
            model.refresh()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled { model.refresh() }
            }
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 11) {
                CodexArtwork(size: 34)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Codex 多开管理器")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                    Text("实例与工作区")
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.muted)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 19)
            .padding(.top, 24)
            .padding(.bottom, 18)

            List(selection: Binding(
                get: { model.page },
                set: { if let page = $0 { model.page = page } }
            )) {
                Section("工作区") {
                    ForEach(ManagerPage.allCases) { page in
                        Label {
                            HStack(spacing: 8) {
                                Text(page.title)
                                Spacer()
                                if page == .instances && model.runningCount > 0 {
                                    Text("\(model.runningCount)")
                                        .font(.system(.caption2, design: .rounded).weight(.semibold))
                                        .monospacedDigit()
                                        .foregroundStyle(Palette.muted)
                                }
                            }
                        } icon: {
                            Image(systemName: page.icon)
                                .symbolRenderingMode(.hierarchical)
                        }
                        .tag(page)
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)

            HStack(spacing: 8) {
                Circle()
                    .fill(model.officialURL == nil ? Palette.dim : Palette.mint)
                    .frame(width: 7, height: 7)
                Text(model.officialURL == nil ? "未找到官方 Codex" : "官方 Codex 已就绪")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Palette.muted)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .background(Palette.rail)
    }

    private var detail: some View {
        Group {
            switch model.page {
            case .instances: InstancePage(model: model)
            case .projects: SharedProjectsPage(model: model)
            case .providers: ProviderPage(model: model)
            case .settings: SettingsPage(model: model)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.background)
        .navigationTitle("Codex 多开管理器")
        .toolbar {
            if model.page == .instances {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        model.editor = .instance(nil)
                    } label: {
                        Label("创建实例", systemImage: "plus")
                    }
                    .help("创建实例（⌘N）")
                }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let notice = model.notice {
                Label(notice, systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Palette.mint)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .background(.regularMaterial, in: Capsule())
                    .overlay { Capsule().strokeBorder(Palette.line.opacity(0.65)) }
                    .padding(22)
                    .allowsHitTesting(false)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.22), value: model.page)
    }
}

struct CodexArtwork: View {
    let size: CGFloat

    private var artwork: NSImage? {
        guard let url = Bundle.main.url(forResource: "ManagerIcon", withExtension: "icns") else { return nil }
        return NSImage(contentsOf: url)
    }

    var body: some View {
        Group {
            if let artwork {
                Image(nsImage: artwork).resizable().scaledToFit()
            } else {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: size * 0.4, weight: .semibold)).foregroundStyle(Palette.accent)
            }
        }
        .frame(width: size, height: size)
        .background(Palette.inset, in: RoundedRectangle(cornerRadius: size * 0.23))
        .accessibilityHidden(true)
    }
}

struct PageTitle<Actions: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(alignment: .center, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.system(size: 27, weight: .semibold, design: .rounded))
                Text(subtitle).font(.system(size: 12)).foregroundStyle(Palette.muted)
            }
            Spacer(minLength: 8)
            actions()
        }
    }
}
