import AppKit
import SwiftUI

struct InstanceEditor: View {
    @ObservedObject var model: ManagerViewModel
    let existing: CodexInstance?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var providerID: UUID?
    @State private var syncWithMainAccount = false
    @State private var syncMainMCPServers = false
    @State private var syncMainSkills = true
    @State private var syncMainPlugins = false
    @State private var applySyncSettingsToAll = false
    @State private var defaultConfig = ""
    @State private var saveError: String?

    private var isNew: Bool { existing == nil }
    private var validName: Bool { !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var nameUsed: Bool {
        model.state.instances.contains { $0.id != existing?.id && $0.name.caseInsensitiveCompare(name.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Form {
                Section("实例") {
                    TextField("实例名称", text: $name, prompt: Text("例如 个人账号、工作项目"))
                    Picker("API 供应商", selection: $providerID) {
                        Text("官方 Codex 登录").tag(Optional<UUID>.none)
                        ForEach(model.state.providers) { provider in
                            Text("\(provider.name) · \(provider.model.isEmpty ? "未设默认模型" : provider.model)")
                                .tag(Optional(provider.id))
                        }
                    }
                    .pickerStyle(.menu)
                }

                Section {
                    Toggle("实时共享对话历史", isOn: $syncWithMainAccount)
                        .help("实例保留自己的登录状态、API 地址和密钥。同一条对话请一次只在一个窗口发送消息。")
                    if syncWithMainAccount || existing?.syncWithMainAccount == true {
                        Text("此实例与主账号使用同一组对话数据库。旧版对话快照会保留在实例目录中。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Toggle("同步主账号 MCP 服务器", isOn: $syncMainMCPServers)
                        .help("从主账号 config.toml 复制 MCP 设置，重启实例后生效。")
                    Toggle("实时共用 Skills 目录", isOn: $syncMainSkills)
                        .help("新建与修改会立即共享。此实例原有 Skills 会留在备份目录。")
                    Toggle("实时共用插件目录与设置", isOn: $syncMainPlugins)
                        .help("启动时同步插件与 marketplace 配置。启用或关闭后需要重启实例。")
                    if model.state.instances.count > 1 || (isNew && !model.state.instances.isEmpty) {
                        Toggle("将这些同步选项应用到所有实例", isOn: $applySyncSettingsToAll)
                            .help("只更新同步选项，不更改各实例的 API、模型或项目。已运行的窗口重启后生效。")
                    }
                } header: {
                    Text("共享内容")
                } footer: {
                    Text("项目文件始终通过原本机路径共用。对话、MCP、Skills 与插件可分别同步。")
                }

                Section {
                    TextEditor(text: $defaultConfig)
                        .font(.system(.body, design: .monospaced))
                        .frame(minHeight: 120)
                        .overlay(alignment: .topLeading) {
                            if defaultConfig.isEmpty {
                                Text("例如\n[features]\nfast_mode = true")
                                    .font(.system(.body, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 8)
                                    .allowsHitTesting(false)
                            }
                        }
                } header: {
                    Text("自定义 Codex 设置")
                } footer: {
                    Text("供应商与密钥在 API 供应商页面管理。")
                }
            }
            .formStyle(.grouped)
            footer
        }
        .frame(width: 560, height: 650)
        .background(Palette.background)
        .onAppear {
            name = existing?.name ?? ""
            providerID = existing?.providerID
            defaultConfig = existing?.defaultConfig ?? ""
            syncWithMainAccount = existing?.syncWithMainAccount ?? false
            syncMainMCPServers = existing?.syncMainMCPServers ?? false
            syncMainSkills = existing?.syncMainSkills ?? true
            syncMainPlugins = existing?.syncMainPlugins ?? false
            applySyncSettingsToAll = false
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 6) {
                Text(isNew ? "创建实例" : "编辑实例").font(.system(size: 18, weight: .semibold))
                Text("选择此实例的登录方式，以及需要共用的对话和资源。")
                    .font(.system(size: 11)).foregroundStyle(Palette.muted)
            }
            Spacer()
            Button { dismiss() } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .help("关闭")
        }
        .padding(.horizontal, 23).padding(.vertical, 18)
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.line).frame(height: 1) }
    }

    private var footer: some View {
        HStack {
            Text(saveError ?? (nameUsed ? "实例名称已存在" : (validName ? "" : "请输入实例名称。")))
                .font(.system(size: 11)).foregroundStyle(saveError != nil || nameUsed ? Palette.danger : Palette.dim)
            Spacer()
            Button("取消") { dismiss() }.buttonStyle(.bordered)
            Button(isNew ? "创建并启动" : "保存设置") { commit() }
                .buttonStyle(.borderedProminent).tint(Palette.button)
                .disabled(!validName || nameUsed)
        }
        .padding(.horizontal, 23).padding(.vertical, 15)
        .overlay(alignment: .top) { Rectangle().fill(Palette.line).frame(height: 1) }
    }

    private func commit() {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var instance = existing ?? CodexInstance()
        instance.name = cleaned
        instance.providerID = providerID
        instance.defaultConfig = defaultConfig.trimmingCharacters(in: .whitespacesAndNewlines)
        instance.syncWithMainAccount = syncWithMainAccount
        instance.syncMainMCPServers = syncMainMCPServers
        instance.syncMainSkills = syncMainSkills
        instance.syncMainPlugins = syncMainPlugins
        do {
            try model.saveInstance(
                instance,
                launchAfterSaving: isNew,
                applySyncSettingsToAll: applySyncSettingsToAll
            )
        } catch {
            saveError = error.localizedDescription
        }
    }
}

struct ProviderEditor: View {
    @ObservedObject var model: ManagerViewModel
    let existing: ProviderProfile?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var notes = ""
    @State private var website = ""
    @State private var baseURL = ""
    @State private var modelName = ""
    @State private var apiKey = ""
    @State private var modelsText = ""
    @State private var agentModel = ""
    @State private var reasoning = ""
    @State private var threads = ""
    @State private var testResult: ProviderResponseProbe?
    @State private var modelsError: String?
    @State private var connectionError: String?
    @State private var saveError: String?
    @State private var isTesting = false
    @State private var isFetchingModels = false
    @State private var keyIsExisting = false
    @State private var removeExistingKey = false
    @FocusState private var focusedField: Field?

    private enum Field { case name, baseURL, model, key, models, agentModel, reasoning, threads }

    private var isNew: Bool { existing == nil }
    private var hasKey: Bool { !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var valid: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))?.scheme != nil
    }

    private var canTest: Bool {
        valid && !modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (hasKey || keyIsExisting)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Form {
                Section {
                    TextField("名称", text: $name, prompt: Text("例如 公司代理、API 中转站"))
                        .focused($focusedField, equals: .name)
                    TextField("备注", text: $notes, prompt: Text("可选"))
                    TextField("官方网站", text: $website, prompt: Text("https://example.com"))
                    TextField("API 请求地址", text: $baseURL, prompt: Text("https://api.example.com/v1"))
                        .font(.system(.body, design: .monospaced))
                        .focused($focusedField, equals: .baseURL)
                } header: {
                    Text("供应商")
                } footer: {
                    Text("使用兼容 Codex Responses API 的中转站。")
                }

                Section {
                    SecureField(isNew ? "粘贴 API Key" : "粘贴新密钥以替换当前密钥", text: $apiKey)
                        .focused($focusedField, equals: .key)
                    if keyIsExisting && !hasKey {
                        LabeledContent("钥匙串") {
                            HStack(spacing: 10) {
                                Label("密钥已保存", systemImage: "checkmark.circle.fill")
                                    .foregroundStyle(Palette.mint)
                                Button("移除密钥", role: .destructive) {
                                    removeExistingKey = true
                                    keyIsExisting = false
                                }
                            }
                        }
                    }
                    if removeExistingKey && !hasKey {
                        Text("保存时将移除钥匙串中的 API Key。")
                            .foregroundStyle(Palette.danger)
                    }
                } header: {
                    Text("API Key")
                } footer: {
                    Text("密钥保存在 macOS 钥匙串中。Codex 执行的本机命令也可能读取它。")
                }

                Section {
                    HStack {
                        TextField("可用模型，以逗号分隔", text: $modelsText,
                                  prompt: Text("gpt-6.2-sol, gpt-6.2-astra"))
                            .focused($focusedField, equals: .models)
                        Button {
                            fetchModels()
                        } label: {
                            if isFetchingModels { ProgressView().controlSize(.small) }
                            else { Label("获取", systemImage: "arrow.down.to.line") }
                        }
                        .disabled(!valid || !(hasKey || keyIsExisting) || isFetchingModels)
                        Button("手动添加…", systemImage: "plus", action: addModel)
                    }
                    if let modelsError {
                        Label("获取模型列表失败：\(modelsError)", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Palette.danger)
                            .textSelection(.enabled)
                    }
                    LabeledContent("默认模型") {
                        HStack {
                            TextField("例如 gpt-6.2-sol", text: $modelName)
                                .font(.system(.body, design: .monospaced))
                                .focused($focusedField, equals: .model)
                            if let models = parsedModels, !models.isEmpty {
                                Menu {
                                    ForEach(models, id: \.self) { value in
                                        Button(value) { modelName = value }
                                    }
                                } label: {
                                    Image(systemName: "chevron.down")
                                }
                                .menuStyle(.borderlessButton)
                            }
                        }
                    }
                } header: {
                    Text("模型")
                } footer: {
                    Text("修改供应商配置后，重新启动使用它的 Codex 实例。")
                }

                Section {
                    TextField("子代理模型", text: $agentModel, prompt: Text("与主模型相同"))
                        .font(.system(.body, design: .monospaced))
                        .focused($focusedField, equals: .agentModel)
                    Picker("推理强度", selection: $reasoning) {
                        Text("默认强度").tag("")
                        ForEach(["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"], id: \.self) { value in
                            Text(value).tag(value)
                        }
                    }
                    .pickerStyle(.menu)
                    TextField("子代理并发上限", text: $threads, prompt: Text("使用 Codex 默认值"))
                        .focused($focusedField, equals: .threads)
                } header: {
                    Text("高级模型映射")
                } footer: {
                    Text("这些选项为可选项。留空时使用 Codex 当前默认设置。")
                }

                Section {
                    Button {
                        testConnection()
                    } label: {
                        if isTesting { ProgressView().controlSize(.small) }
                        else { Label("测试连接", systemImage: "bolt") }
                    }
                    .disabled(!canTest || isTesting)
                    if let testResult {
                        Label("响应成功 · \(testResult.milliseconds) ms", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(Palette.mint)
                    }
                    if let connectionError {
                        Label("连接测试失败：\(connectionError)", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Palette.danger)
                            .textSelection(.enabled)
                    }
                } header: {
                    Text("连接测试")
                } footer: {
                    Text("最多请求 16 个输出 token。供应商可能会对此请求计费。")
                }
            }
            .formStyle(.grouped)
            footer
        }
        .frame(width: 650, height: 705)
        .background(Palette.background)
        .onAppear(perform: populate)
    }

    private var parsedModels: [String]? {
        let values = modelsText.split { ",\n\r\t ".contains($0) }.map(String.init).filter { !$0.isEmpty }
        var seen = Set<String>()
        let unique = values.filter { seen.insert($0).inserted }
        return unique.isEmpty ? nil : unique
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 6) {
                Text(isNew ? "添加 API 供应商" : "编辑 API 供应商").font(.system(size: 18, weight: .semibold))
                Text("为 Codex 保存一套独立的中转站配置。")
                    .font(.system(size: 11)).foregroundStyle(Palette.muted)
            }
            Spacer()
            Button { dismiss() } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .help("关闭")
        }
        .padding(.horizontal, 23).padding(.vertical, 18)
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.line).frame(height: 1) }
    }

    private var footer: some View {
        HStack {
            Text(saveError ?? (valid ? "默认模型可留空，使用 Codex 当前默认模型。" : "请填写供应商名称和 API 地址。"))
                .font(.system(size: 11)).foregroundStyle(saveError == nil ? Palette.muted : Palette.danger)
            Spacer()
            Button("取消") { dismiss() }.buttonStyle(.bordered)
            Button(isNew ? "添加供应商" : "保存供应商") { commit() }
                .buttonStyle(.borderedProminent).tint(Palette.button).disabled(!valid)
        }
        .padding(.horizontal, 23).padding(.vertical, 15)
        .overlay(alignment: .top) { Rectangle().fill(Palette.line).frame(height: 1) }
    }

    private func populate() {
        guard let existing else { return }
        name = existing.name
        notes = existing.notes
        website = existing.website
        baseURL = existing.baseURL
        modelName = existing.model
        modelsText = existing.models.joined(separator: ", ")
        agentModel = existing.agentModel
        reasoning = existing.agentReasoning
        threads = existing.agentThreads.map(String.init) ?? ""
        keyIsExisting = (try? model.store.hasKey(for: existing.id)) == true
    }

    private func commit() {
        let profile = ProviderProfile(
            id: existing?.id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            baseURL: baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            model: modelName.trimmingCharacters(in: .whitespacesAndNewlines),
            notes: notes.trimmingCharacters(in: .whitespacesAndNewlines),
            website: website.trimmingCharacters(in: .whitespacesAndNewlines),
            models: parsedModels ?? [],
            agentModel: agentModel.trimmingCharacters(in: .whitespacesAndNewlines),
            agentReasoning: reasoning,
            agentThreads: Int(threads.trimmingCharacters(in: .whitespacesAndNewlines))
        )
        let count = threads.trimmingCharacters(in: .whitespacesAndNewlines)
        if !count.isEmpty && Int(count) == nil {
            saveError = "子代理并发上限须为整数。"
            return
        }
        do {
            try model.saveProvider(profile, key: apiKey, removeExistingKey: removeExistingKey)
        } catch {
            saveError = error.localizedDescription
        }
    }

    private func fetchModels() {
        isFetchingModels = true
        modelsError = nil
        Task {
            do {
                let key = try probeKey()
                let temporary = profileForProbe()
                let result = try await model.store.fetchModels(profile: temporary, key: key)
                var seen = Set<String>()
                modelsText = result.models.filter { seen.insert($0).inserted }.joined(separator: ", ")
            } catch {
                modelsError = error.localizedDescription
            }
            isFetchingModels = false
        }
    }

    private func testConnection() {
        isTesting = true
        connectionError = nil
        testResult = nil
        Task {
            do {
                let key = try probeKey()
                testResult = try await model.store.testResponses(profile: profileForProbe(), key: key)
            } catch {
                connectionError = error.localizedDescription
            }
            isTesting = false
        }
    }

    private func probeKey() throws -> String {
        let value = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty, let existing { return try model.key(for: existing.id) }
        return value
    }

    private func profileForProbe() -> ProviderProfile {
        ProviderProfile(
            id: existing?.id ?? UUID(), name: name, baseURL: baseURL.trimmingCharacters(in: .whitespacesAndNewlines), model: modelName,
            notes: notes, website: website, models: parsedModels ?? [], agentModel: agentModel, agentReasoning: reasoning,
            agentThreads: Int(threads)
        )
    }

    private func addModel() {
        let alert = NSAlert()
        alert.messageText = "添加模型"
        alert.informativeText = "输入完整模型名称。"
        alert.alertStyle = .informational
        let input = NSTextField(string: "")
        input.placeholderString = "gpt-5.6-sol"
        input.frame = NSRect(x: 0, y: 0, width: 290, height: 24)
        alert.accessoryView = input
        alert.addButton(withTitle: "添加")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            let value = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return }
            var values = parsedModels ?? []
            if !values.contains(value) { values.append(value) }
            modelsText = values.joined(separator: ", ")
            if modelName.isEmpty { modelName = value }
        }
    }
}

struct ImportReview: View {
    @ObservedObject var model: ManagerViewModel
    let imports: [ProviderImport]
    @Environment(\.dismiss) private var dismiss
    @State private var selected = Set<UUID>()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Text("导入供应商").font(.system(size: 17, weight: .semibold))
                    Text("请检查待导入项目。现有同名供应商会自动重命名。")
                        .font(.system(size: 11)).foregroundStyle(Palette.muted)
                }
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(Palette.muted) }
                    .buttonStyle(.plain)
            }
            .padding(22).overlay(alignment: .bottom) { Rectangle().fill(Palette.line).frame(height: 1) }

            List(imports) { item in
                Toggle(isOn: Binding(
                    get: { selected.contains(item.profile.id) },
                    set: { isSelected in
                        if isSelected { selected.insert(item.profile.id) } else { selected.remove(item.profile.id) }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(item.profile.name).font(.system(size: 12, weight: .medium))
                            if item.key != nil {
                                Label("含 API Key", systemImage: "key.fill").font(.system(size: 9)).foregroundStyle(Palette.mint)
                            }
                        }
                        Text(item.profile.baseURL).font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Palette.dim).lineLimit(1).truncationMode(.middle)
                    }
                }
                .toggleStyle(.checkbox)
                .listRowBackground(Color.clear)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)

            HStack {
                Button("全选") { selected = Set(imports.map(\.profile.id)) }.buttonStyle(.bordered)
                Text("已选择 \(selected.count) / \(imports.count)")
                    .font(.system(size: 11)).foregroundStyle(Palette.dim)
                Spacer()
                Button("取消") { dismiss() }.buttonStyle(.bordered)
                Button("导入所选") { model.importSelected(imports, selectedIDs: selected) }
                    .buttonStyle(.borderedProminent).tint(Palette.button).disabled(selected.isEmpty)
            }
            .padding(16).overlay(alignment: .top) { Rectangle().fill(Palette.line).frame(height: 1) }
        }
        .frame(width: 520, height: 430)
        .background(Palette.background)
        .onAppear { selected = Set(imports.map(\.profile.id)) }
    }
}
