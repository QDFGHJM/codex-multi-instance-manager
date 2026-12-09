import SwiftUI

struct ProviderPage: View {
    @ObservedObject var model: ManagerViewModel
    @State private var search = ""

    private var filtered: [ProviderProfile] {
        guard !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return model.state.providers }
        return model.state.providers.filter {
            $0.name.localizedCaseInsensitiveContains(search) ||
            $0.baseURL.localizedCaseInsensitiveContains(search) ||
            $0.notes.localizedCaseInsensitiveContains(search)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageTitle(title: "API 供应商", subtitle: "维护兼容 Codex 的 API 中转站配置。密钥单独保存在 macOS 钥匙串。") {
                Menu {
                    Button { model.chooseImport() } label: { Label("导入供应商配置…", systemImage: "square.and.arrow.down") }
                    Button { model.exportProviders() } label: { Label("导出 JSON（不含密钥）…", systemImage: "square.and.arrow.up") }
                } label: {
                    Label("导入 / 导出", systemImage: "arrow.left.arrow.right")
                }
                .buttonStyle(.bordered)
                .fixedSize()
                Button { model.editor = .provider(nil) } label: { Label("添加供应商", systemImage: "plus") }
                    .buttonStyle(.borderedProminent).tint(Palette.button)
            }

            if model.state.providers.isEmpty {
                emptyState
            } else {
                List {
                    if filtered.isEmpty {
                        ContentUnavailableView.search(text: search)
                            .listRowSeparator(.hidden)
                    } else {
                        ForEach(filtered) { profile in
                            ProviderRow(profile: profile, model: model)
                        }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .searchable(text: $search, prompt: "搜索名称或 API 地址")
                .accessibilityIdentifier("providers.list")
            }
        }
        .padding(.horizontal, 25)
        .padding(.top, 24)
        .padding(.bottom, 18)
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("还没有 API 供应商", systemImage: "server.rack")
        } description: {
            Text("导入现有配置，或手动添加 API 地址和模型。")
        } actions: {
            HStack(spacing: 9) {
                Button { model.chooseImport() } label: {
                    Label("导入配置", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
                Button { model.editor = .provider(nil) } label: {
                    Label("手动添加", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent).tint(Palette.button)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ProviderRow: View {
    let profile: ProviderProfile
    @ObservedObject var model: ManagerViewModel
    private var isBusy: Bool { model.busy.contains(profile.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 11) {
                Image(systemName: "server.rack")
                    .font(.system(size: 16))
                    .foregroundStyle(Palette.accent)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(profile.name).font(.system(size: 13, weight: .semibold))
                        Text(profile.model.isEmpty ? "未设置模型" : profile.model)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Palette.muted)
                            .lineLimit(1)
                    }
                    Text(profile.baseURL.isEmpty ? "尚未设置 API 地址" : profile.baseURL)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Palette.dim)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 8)
                if model.keyedProviders.contains(profile.id) {
                    Label("密钥已保存", systemImage: "key.fill")
                        .foregroundStyle(Palette.mint)
                        .font(.system(size: 10))
                } else {
                    Label("缺少密钥", systemImage: "key")
                        .foregroundStyle(Palette.dim)
                        .font(.system(size: 10))
                }

                Button {
                    model.fetchModels(profile)
                } label: {
                    if isBusy {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.down.to.line")
                    }
                }
                .buttonStyle(.borderless)
                .help("获取模型列表")
                .disabled(isBusy || !model.keyedProviders.contains(profile.id))

                Button {
                    model.editor = .provider(profile)
                } label: {
                    Label("编辑", systemImage: "slider.horizontal.3")
                }
                .buttonStyle(.borderless)

                Menu {
                    Button { model.editor = .provider(profile) } label: { Label("编辑供应商", systemImage: "pencil") }
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(profile.baseURL, forType: .string)
                        model.showNotice("API 地址已复制")
                    } label: { Label("复制 API 地址", systemImage: "doc.on.doc") }
                    Divider()
                    Button(role: .destructive) { model.deleteProvider(profile) } label: { Label("删除供应商", systemImage: "trash") }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.borderlessButton)
                .help("更多供应商操作")
                .fixedSize()
            }

            if let result = model.testResults[profile.id] {
                Text(result)
                    .font(.system(size: 10))
                    .foregroundStyle(result.hasPrefix("连接失败") ? Palette.danger : Palette.mint)
                    .textSelection(.enabled)
                    .padding(.leading, 35)
            }

            if !profile.models.isEmpty {
                Text("\(profile.models.count) 个可用模型")
                    .font(.system(size: 10))
                    .foregroundStyle(Palette.dim)
                    .padding(.leading, 35)
            }
        }
        .padding(.vertical, 4)
    }
}

struct SettingsPage: View {
    @ObservedObject var model: ManagerViewModel
    @AppStorage("appearanceMode") private var appearanceMode = "system"

    var body: some View {
        Form {
            Section("外观") {
                Picker("外观模式", selection: $appearanceMode) {
                    Label("跟随系统", systemImage: "circle.lefthalf.filled").tag("system")
                    Label("浅色", systemImage: "sun.max").tag("light")
                    Label("深色", systemImage: "moon").tag("dark")
                }
                .pickerStyle(.segmented)
                Text("使用 macOS 外观，或固定应用的浅色与深色模式。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Section("应用") {
                LabeledContent("官方 Codex") {
                    Text(model.officialURL?.path ?? "未在 /Applications 中找到")
                        .textSelection(.enabled)
                        .lineLimit(1)
                }
                LabeledContent("实例数据位置") {
                    HStack(spacing: 10) {
                        Text(model.store.rootURL.path)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Button("在访达中显示") {
                            NSWorkspace.shared.activateFileViewerSelecting([model.store.rootURL])
                        }
                    }
                }
            }

            Section("安全与配置") {
                LabeledContent("API 密钥", value: "由 macOS 钥匙串加密保存，供应商导出文件不含密钥。")
                LabeledContent("Codex 配置", value: "每个实例使用独立的 CODEX_HOME 和 Electron 数据目录。")
                LabeledContent("Dock 图标", value: "遵循官方应用的默认图标，不修改主账号图标。")
            }

            Section("帮助") {
                HStack(spacing: 10) {
                    Button { model.chooseImport() } label: {
                        Label("导入配置", systemImage: "square.and.arrow.down")
                    }
                    Button { model.exportProviders() } label: {
                        Label("导出供应商", systemImage: "square.and.arrow.up")
                    }
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.store.rootURL.path, forType: .string)
                        model.showNotice("管理器数据目录已复制")
                    } label: {
                        Label("复制数据路径", systemImage: "doc.on.doc")
                    }
                }
                .buttonStyle(.borderless)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(Palette.background)
        .padding(.horizontal, 24)
        .padding(.top, 12)
    }
}
