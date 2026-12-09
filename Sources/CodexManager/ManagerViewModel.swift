import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum ManagerPage: String, CaseIterable, Identifiable {
    case instances, projects, providers, settings
    var id: Self { self }
    var title: String {
        switch self {
        case .instances: "Codex 实例"
        case .projects: "共享项目"
        case .providers: "API 供应商"
        case .settings: "设置"
        }
    }
    var icon: String {
        switch self {
        case .instances: "macwindow.on.rectangle"
        case .projects: "folder.badge.gearshape"
        case .providers: "server.rack"
        case .settings: "gearshape"
        }
    }
}

enum ManagerEditor: Identifiable {
    case instance(CodexInstance?)
    case provider(ProviderProfile?)
    case importProviders([ProviderImport])

    var id: String {
        switch self {
        case .instance(let value): "instance-\(value?.id.uuidString ?? "new")"
        case .provider(let value): "provider-\(value?.id.uuidString ?? "new")"
        case .importProviders: "import"
        }
    }
}

struct ManagerAlert: Identifiable {
    var id = UUID()
    var title: String
    var message: String
    var button = "删除"
    var action: (() -> Void)?
}

@MainActor
final class ManagerViewModel: ObservableObject {
    @Published private(set) var state = ManagerState()
    @Published var page = ManagerPage.instances
    @Published var editor: ManagerEditor?
    @Published var alert: ManagerAlert?
    @Published private(set) var notice: String?
    @Published private(set) var busy: Set<UUID> = []
    @Published private(set) var keyedProviders: Set<UUID> = []
    @Published private(set) var running: [UUID: Bool] = [:]
    @Published private(set) var testResults: [UUID: String] = [:]
    @Published private(set) var statusMessages: [UUID: String] = [:]

    let store: ProviderStore
    private var noticeTask: Task<Void, Never>?
    private var loaded = false

    init(store: ProviderStore = ProviderStore()) {
        self.store = store
        refresh()
    }

    var officialURL: URL? { CodexLauncher.officialApp() }
    var runningCount: Int { running.values.filter { $0 }.count }
    func refresh() {
        guard loaded else {
            do {
                state = try store.load()
                loaded = true
                refreshKeys()
                importKnownMainProjects()
                refresh()
            } catch {
                fail("无法读取管理器数据", error)
            }
            return
        }
        importKnownMainProjects()
        let current = Dictionary(uniqueKeysWithValues: state.instances.map { instance in
            (instance.id, CodexLauncher.isRunning(instance: instance, rootURL: store.paths(for: instance.id).root))
        })
        for instance in state.instances where current[instance.id] != true && !busy.contains(instance.id) {
            // Retry on subsequent refreshes if the Keychain or file system is busy.
            try? store.removeManagedAPICredentialsIfKeyMissing(instanceID: instance.id)
        }
        if running != current { running = current }
    }

    private func refreshKeys() {
        keyedProviders = Set(state.providers.compactMap { profile in
            ((try? store.hasKey(for: profile.id)) == true) ? profile.id : nil
        })
    }

    private func importKnownMainProjects() {
        guard let discovered = try? MainProjectDiscovery.discover(), !discovered.isEmpty else { return }
        var replacement = state
        var knownPaths = Set(replacement.sharedProjects.map { $0.url.path })
        replacement.sharedProjects.append(contentsOf: discovered.filter { knownPaths.insert($0.url.path).inserted })
        guard replacement.sharedProjects != state.sharedProjects else { return }
        try? commit(replacement)
    }

    private func commit(_ replacement: ManagerState) throws {
        guard loaded else { throw ProviderStoreError.invalidConfiguration("管理器数据尚未正常加载。") }
        try store.save(replacement)
        state = replacement
    }

    func saveInstance(
        _ instance: CodexInstance,
        launchAfterSaving: Bool,
        applySyncSettingsToAll: Bool = false
    ) throws {
        var instance = instance
        instance.name = instance.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instance.name.isEmpty else {
            throw ProviderStoreError.invalidConfiguration("请输入实例名称。")
        }
        guard !state.instances.contains(where: {
            $0.id != instance.id && $0.name.caseInsensitiveCompare(instance.name) == .orderedSame
        }) else {
            throw ProviderStoreError.invalidConfiguration("实例名称已存在。")
        }

        var replacement = state
        if let index = replacement.instances.firstIndex(where: { $0.id == instance.id }) {
            replacement.instances[index] = instance
        } else {
            replacement.instances.append(instance)
        }
        if applySyncSettingsToAll {
            for index in replacement.instances.indices where replacement.instances[index].id != instance.id {
                replacement.instances[index].syncWithMainAccount = instance.syncWithMainAccount
                replacement.instances[index].syncMainMCPServers = instance.syncMainMCPServers
                replacement.instances[index].syncMainSkills = instance.syncMainSkills
                replacement.instances[index].syncMainPlugins = instance.syncMainPlugins
            }
        }
        try commit(replacement)
        editor = nil
        if launchAfterSaving { launch(instance) }
        else if applySyncSettingsToAll { showNotice("同步选项已应用到所有实例，运行中的窗口重启后生效") }
        else { showNotice(isRunning(instance) ? "设置已保存，重启实例后生效" : "实例设置已保存") }
    }

    func duplicate(_ instance: CodexInstance) {
        var index = 2
        while state.instances.contains(where: {
            $0.name.caseInsensitiveCompare("\(instance.name) \(index)") == .orderedSame
        }) { index += 1 }
        let copy = CodexInstance(
            name: "\(instance.name) \(index)",
            providerID: instance.providerID,
            defaultConfig: instance.defaultConfig,
            syncWithMainAccount: instance.syncWithMainAccount,
            syncMainMCPServers: instance.syncMainMCPServers,
            syncMainSkills: instance.syncMainSkills,
            syncMainPlugins: instance.syncMainPlugins,
            workspacePath: instance.workspacePath
        )
        do { try saveInstance(copy, launchAfterSaving: true) }
        catch { fail("无法复制实例", error) }
    }

    func deleteInstance(_ instance: CodexInstance) {
        guard !busy.contains(instance.id) else {
            alert = ManagerAlert(title: "实例正在处理中", message: "等待「\(instance.name)」的当前操作完成后再删除。")
            return
        }
        guard !hasRunningProcess(instance) else {
            alert = ManagerAlert(title: "实例正在运行", message: "退出「\(instance.name)」后再删除。")
            return
        }
        alert = ManagerAlert(title: "删除 Codex 实例", message: "「\(instance.name)」的设置、登录和会话数据将被删除。") { [weak self] in
            guard let self else { return }
            guard !self.busy.contains(instance.id) else {
                self.alert = ManagerAlert(title: "实例正在处理中", message: "等待「\(instance.name)」的当前操作完成后再删除。")
                return
            }
            guard !self.hasRunningProcess(instance) else {
                self.alert = ManagerAlert(title: "实例正在运行", message: "退出「\(instance.name)」后再删除。")
                return
            }
            var replacement = self.state
            do {
                try self.store.removeInstance(instance.id, from: &replacement)
                self.state = replacement
                self.refresh()
                self.showNotice("实例已删除")
            } catch {
                if let saved = try? self.store.load() { self.state = saved }
                self.fail("删除实例失败", error)
            }
        }
    }

    private func hasRunningProcess(_ instance: CodexInstance) -> Bool {
        CodexLauncher.isRunning(instance: instance, rootURL: store.paths(for: instance.id).root)
    }

    func addSharedProject(at url: URL) {
        let folder = url.standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard folder.isFileURL, FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            alert = ManagerAlert(title: "项目文件夹无效", message: "请选择仍然存在的本机文件夹。")
            return
        }
        guard !state.sharedProjects.contains(where: { $0.url.path == folder.path }) else {
            showNotice("此项目已添加")
            return
        }
        var replacement = state
        replacement.sharedProjects.append(SharedProjectFolder(name: folder.lastPathComponent, path: folder.path))
        do {
            try commit(replacement)
            showNotice("已添加共享项目")
        } catch { fail("添加项目失败", error) }
    }

    func discoverMainProjects() {
        do {
            let discovered = try MainProjectDiscovery.discover()
            var replacement = state
            var knownPaths = Set(replacement.sharedProjects.map { $0.url.path })
            let newProjects = discovered.filter { knownPaths.insert($0.url.path).inserted }
            replacement.sharedProjects.append(contentsOf: newProjects)
            try commit(replacement)
            showNotice(newProjects.isEmpty
                ? "主账号项目已检查，没有新的本机文件夹"
                : "已发现并添加 \(newProjects.count) 个主账号项目")
        } catch {
            alert = ManagerAlert(title: "无法发现主账号项目", message: error.localizedDescription)
        }
    }

    func removeSharedProject(_ project: SharedProjectFolder) {
        var replacement = state
        replacement.sharedProjects.removeAll { $0.id == project.id }
        do {
            try commit(replacement)
            showNotice("已从列表移除项目，原文件夹未删除")
        } catch { fail("移除项目失败", error) }
    }

    func setProjectCategory(_ project: SharedProjectFolder, category: String) {
        guard let index = state.sharedProjects.firstIndex(where: { $0.id == project.id }) else { return }
        var replacement = state
        replacement.sharedProjects[index].category = category.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try commit(replacement)
            showNotice(replacement.sharedProjects[index].category.isEmpty ? "已清除项目分类" : "项目分类已更新")
        } catch { fail("更新项目分类失败", error) }
    }

    func openProject(_ project: SharedProjectFolder, in instance: CodexInstance) {
        guard !hasRunningProcess(instance) else {
            alert = ManagerAlert(
                title: "实例正在运行",
                message: "为了把项目准确发送到「\(instance.name)」的独立窗口，请先退出该实例，再选择此项目启动。"
            )
            return
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: project.url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            alert = ManagerAlert(title: "项目文件夹不可用", message: "请从列表移除失效路径，或重新添加此项目文件夹。")
            return
        }
        var updated = instance
        updated.workspacePath = project.url.path
        do { try saveInstance(updated, launchAfterSaving: true) }
        catch { fail("无法打开项目", error) }
    }

    func saveProvider(_ profile: ProviderProfile, key: String, removeExistingKey: Bool = false) throws {
        let newKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        try store.validate(profile: profile)
        let oldKey = try store.key(for: profile.id)
        if !newKey.isEmpty {
            try store.validate(key: newKey)
            try store.setKey(newKey, for: profile.id)
        } else if removeExistingKey {
            try store.removeKey(for: profile.id)
        }
        var replacement = state
        if let index = replacement.providers.firstIndex(where: { $0.id == profile.id }) {
            replacement.providers[index] = profile
        } else {
            replacement.providers.append(profile)
        }
        let keyChanged = !newKey.isEmpty || removeExistingKey
        let removedKey = removeExistingKey && newKey.isEmpty
        do {
            try commit(replacement)
        } catch {
            if keyChanged {
                if let oldKey {
                    try? store.setKey(oldKey, for: profile.id)
                } else {
                    try? store.removeKey(for: profile.id)
                }
            }
            throw error
        }
        if !newKey.isEmpty {
            keyedProviders.insert(profile.id)
        } else if removedKey {
            keyedProviders.remove(profile.id)
        }
        editor = nil
        let associated = state.instances.filter { $0.providerID == profile.id }
        let inUse = associated.contains { isRunning($0) }
        if removedKey {
            let runningCount = associated.filter { isRunning($0) }.count
            showNotice(runningCount > 0
                ? "API Key 已移除；运行中的实例退出后会清理旧缓存"
                : "API Key 已移除，停止实例的旧缓存会自动清理")
        } else {
            showNotice(inUse ? "配置已保存，重启相关实例后生效" : "供应商已保存")
        }
    }

    func deleteProvider(_ profile: ProviderProfile) {
        let attached = state.instances.filter { $0.providerID == profile.id }
        let message = attached.isEmpty
            ? "删除「\(profile.name)」及其钥匙串密钥吗？"
            : "「\(profile.name)」及其钥匙串密钥将被删除。关联的 \(attached.count) 个实例将在下次启动时使用官方登录。"
        alert = ManagerAlert(title: "删除供应商", message: message) { [weak self] in
            guard let self else { return }
            var replacement = self.state
            do {
                try self.store.removeProvider(profile.id, from: &replacement)
                self.state = replacement
                self.keyedProviders.remove(profile.id)
                self.showNotice("供应商已删除")
            } catch { self.fail("删除供应商失败", error) }
        }
    }

    func launch(_ instance: CodexInstance) {
        guard officialURL != nil else {
            alert = ManagerAlert(title: "未找到官方 Codex", message: "请先安装官方 Codex 应用，再启动此实例。")
            return
        }
        guard busy.insert(instance.id).inserted else { return }
        statusMessages[instance.id] = "正在启动…"
        Task {
            defer {
                busy.remove(instance.id)
                statusMessages[instance.id] = nil
                refresh()
            }
            do {
                let root = store.paths(for: instance.id).root
                if !CodexLauncher.isRunning(instance: instance, rootURL: root) {
                    let profile = provider(for: instance)
                    if let profile, try store.key(for: profile.id) == nil {
                        throw ProviderStoreError.invalidConfiguration("请先为「\(profile.name)」添加 API Key。")
                    }
                    let preparationStore = store
                    let environment = try await Task.detached(priority: .userInitiated) {
                        try preparationStore.prepare(instance: instance, provider: profile)
                    }.value
                    let workspace: URL?
                    if let path = instance.workspacePath {
                        let candidate = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
                        var isDirectory: ObjCBool = false
                        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
                              isDirectory.boolValue else {
                            throw ProviderStoreError.invalidConfiguration("此实例关联的项目文件夹已不存在，请从「共享项目」页重新选择。")
                        }
                        workspace = candidate
                    } else {
                        workspace = nil
                    }
                    _ = try await CodexLauncher.launch(
                        instance: instance,
                        dataDirectory: root,
                        environment: environment,
                        workspaceURL: workspace
                    )
                } else {
                    _ = try await CodexLauncher.launch(instance: instance, dataDirectory: root, environment: [:])
                }
                showNotice("「\(instance.name)」已启动")
            } catch { fail("无法启动 Codex", error) }
        }
    }

    func stop(_ instance: CodexInstance) {
        do {
            try CodexLauncher.stop(instance: instance, dataDirectory: store.paths(for: instance.id).root)
            refresh()
            showNotice("正在退出「\(instance.name)」")
        } catch { fail("无法退出 Codex", error) }
    }

    func isRunning(_ instance: CodexInstance) -> Bool { running[instance.id] == true }

    func instanceRoot(_ instance: CodexInstance) -> URL { store.paths(for: instance.id).root }

    func key(for providerID: UUID) throws -> String { try store.key(for: providerID) ?? "" }

    func provider(for instance: CodexInstance) -> ProviderProfile? {
        state.providers.first { $0.id == instance.providerID }
    }

    private func readImport(_ url: URL, authURL: URL? = nil) {
        do { editor = .importProviders(try store.importProviders(from: url, authURL: authURL)) }
        catch { fail("导入失败", error) }
    }

    func chooseImport() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json, UTType(filenameExtension: "sql") ?? .plainText,
                                    UTType(filenameExtension: "toml") ?? .plainText]
        panel.canChooseDirectories = false
        panel.message = "选择 CC Switch 的 SQL / JSON 备份，或 Codex config.toml。"
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                if url.pathExtension.lowercased() == "toml" { self?.chooseAuth(for: url) }
                else { self?.readImport(url) }
            }
        }
    }

    private func chooseAuth(for config: URL) {
        let prompt = NSAlert()
        prompt.messageText = "同时导入 API Key？"
        prompt.informativeText = "可另选 Codex 的 auth.json，或先导入配置，稍后在供应商设置中填入密钥。"
        prompt.addButton(withTitle: "选择 auth.json…")
        prompt.addButton(withTitle: "仅导入配置")
        if prompt.runModal() != .alertFirstButtonReturn {
            readImport(config)
            return
        }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        panel.directoryURL = config.deletingLastPathComponent()
        panel.begin { [weak self] response in
            Task { @MainActor in
                if response == .OK, let authURL = panel.url { self?.readImport(config, authURL: authURL) }
            }
        }
    }

    func importSelected(_ imports: [ProviderImport], selectedIDs: Set<UUID>) {
        let selected = imports.filter { selectedIDs.contains($0.id) }
        guard !selected.isEmpty else { return }
        var replacement = state
        var writtenKeys: [UUID] = []
        do {
            for item in selected {
                var profile = item.profile
                profile.id = UUID()
                let name = profile.name
                var suffix = 2
                while replacement.providers.contains(where: { $0.name.caseInsensitiveCompare(profile.name) == .orderedSame }) {
                    profile.name = "\(name) (\(suffix))"
                    suffix += 1
                }
                if let key = item.key, !key.isEmpty {
                    try store.validate(key: key)
                    try store.setKey(key, for: profile.id)
                    writtenKeys.append(profile.id)
                }
                replacement.providers.append(profile)
            }
            try commit(replacement)
            keyedProviders.formUnion(writtenKeys)
            editor = nil
            showNotice("已导入 \(selected.count) 个供应商")
        } catch {
            for id in writtenKeys { try? store.removeKey(for: id) }
            fail("导入失败", error)
        }
    }

    func exportProviders() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "codex-providers.json"
        panel.allowedContentTypes = [.json]
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                guard let self else { return }
                do {
                    try self.store.exportProviders(self.state.providers, to: url)
                    self.showNotice("配置已导出，文件不含 API Key")
                } catch { self.fail("导出失败", error) }
            }
        }
    }

    func fetchModels(_ profile: ProviderProfile) {
        guard busy.insert(profile.id).inserted else { return }
        testResults[profile.id] = nil
        Task {
            defer { busy.remove(profile.id) }
            do {
                let result = try await store.fetchModels(profile: profile, key: key(for: profile.id))
                var replacement = state
                if let index = replacement.providers.firstIndex(where: { $0.id == profile.id }),
                   replacement.providers[index].baseURL == profile.baseURL {
                    replacement.providers[index].models = result.models
                    try commit(replacement)
                    showNotice("模型列表已更新")
                }
                testResults[profile.id] = "找到 \(result.models.count) 个模型 · \(result.milliseconds) ms"
            } catch {
                testResults[profile.id] = "连接失败 · \(error.localizedDescription)"
            }
        }
    }

    func showNotice(_ value: String) {
        noticeTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) { notice = value }
        noticeTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2.6)) } catch { return }
            withAnimation(.easeInOut(duration: 0.2)) { self?.notice = nil }
        }
    }

    private func fail(_ title: String, _ error: Error) {
        alert = ManagerAlert(title: title, message: error.localizedDescription)
    }
}
