import AppKit
import SwiftUI

struct InstancePage: View {
    @ObservedObject var model: ManagerViewModel
    @State private var search = ""
    @State private var selection = Set<UUID>()
    @State private var sortOrder = [KeyPathComparator(\CodexInstance.name)]

    private var filtered: [CodexInstance] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let instances = model.state.instances.filter { instance in
            guard !query.isEmpty else { return true }
            let profile = model.provider(for: instance)
            return instance.name.localizedCaseInsensitiveContains(query)
                || (profile?.name.localizedCaseInsensitiveContains(query) ?? false)
                || (profile?.model.localizedCaseInsensitiveContains(query) ?? false)
        }
        return instances.sorted(using: sortOrder)
    }

    private var selectedInstance: CodexInstance? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return model.state.instances.first { $0.id == id }
    }

    private var selectedItems: [CodexInstance] {
        model.state.instances.filter { selection.contains($0.id) }
    }

    private var startableSelection: [CodexInstance] {
        selectedItems.filter { !model.isRunning($0) && !model.busy.contains($0.id) }
    }

    private var stoppableSelection: [CodexInstance] {
        selectedItems.filter { model.isRunning($0) && !model.busy.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("运行概览")
                        .font(.system(size: 27, weight: .semibold, design: .rounded))
                    Text("独立管理账号、模型与 Codex 工作窗口。")
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.muted)
                }

                Spacer()

                Label("\(model.runningCount) / \(model.state.instances.count) 运行中", systemImage: "circle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(model.runningCount > 0 ? Palette.mint : Palette.muted)
                    .labelStyle(.titleAndIcon)
                    .accessibilityLabel("\(model.runningCount) 个实例运行中，共 \(model.state.instances.count) 个")
            }

            if model.state.instances.isEmpty {
                emptyState
            } else if filtered.isEmpty {
                noSearchResults
            } else {
                HStack(alignment: .top, spacing: 0) {
                    instanceTable

                    if let selectedInstance {
                        Divider()
                        InstanceInspector(instance: selectedInstance, model: model)
                            .frame(width: 258)
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                .background(Palette.panel, in: RoundedRectangle(cornerRadius: 12))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Palette.line.opacity(0.75))
                        .allowsHitTesting(false)
                }
                .animation(.snappy(duration: 0.2), value: selectedInstance?.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .padding(.horizontal, 25)
        .padding(.top, 24)
        .padding(.bottom, 22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: model.state.instances) { _, instances in
            selection.formIntersection(Set(instances.map(\.id)))
        }
        .toolbar {
            ToolbarItem(placement: .secondaryAction) {
                Menu {
                    Button {
                        startableSelection.forEach(model.launch)
                    } label: {
                        Label("启动选中实例（\(startableSelection.count)）", systemImage: "play.fill")
                    }
                    .disabled(startableSelection.isEmpty || model.officialURL == nil)

                    Button {
                        stoppableSelection.forEach(model.stop)
                    } label: {
                        Label("退出选中实例（\(stoppableSelection.count)）", systemImage: "stop.fill")
                    }
                    .disabled(stoppableSelection.isEmpty)
                } label: {
                    Label("批量操作", systemImage: "rectangle.stack")
                }
                .help("对多个选中实例执行启动或退出操作")
            }
        }
    }

    private var instanceTable: some View {
        Table(filtered, selection: $selection, sortOrder: $sortOrder) {
            TableColumn("实例", value: \.name) { instance in
                instanceName(instance)
                    .contextMenu { instanceActions(instance) }
            }
            .width(min: 180, ideal: 205)

            TableColumn("账号与模型") { (instance: CodexInstance) in
                accountSummary(instance)
            }
            .width(min: 128, ideal: 150)

            TableColumn("同步内容") { (instance: CodexInstance) in
                syncSummary(instance)
            }
            .width(min: 90, ideal: 108)

            TableColumn("状态") { (instance: CodexInstance) in
                StatusPill(
                    text: model.statusMessages[instance.id] ?? (model.isRunning(instance) ? "运行中" : "已停止"),
                    running: model.isRunning(instance),
                    loading: model.busy.contains(instance.id)
                )
            }
            .width(min: 68, ideal: 78)

            TableColumn("操作") { (instance: CodexInstance) in
                launchControl(instance)
            }
            .width(min: 60, ideal: 70)
        }
        .searchable(text: $search, prompt: "搜索实例、供应商或模型")
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .frame(height: min(CGFloat(filtered.count) * 44 + 40, 600))
        .accessibilityIdentifier("instances.table")
    }

    private func instanceName(_ instance: CodexInstance) -> some View {
        HStack(spacing: 10) {
            CodexArtwork(size: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(instance.name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
            Text(instance.workspacePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "独立工作区")
                    .font(.system(size: 10))
                    .foregroundStyle(Palette.dim)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 3)
    }

    private func accountSummary(_ instance: CodexInstance) -> some View {
        let profile = model.provider(for: instance)
        return VStack(alignment: .leading, spacing: 3) {
            Text(profile?.name ?? "Codex 官方登录")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(profile == nil ? Palette.muted : Palette.accent)
                .lineLimit(1)
            Text(profile?.model.isEmpty == false ? profile!.model : "默认模型")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Palette.dim)
                .lineLimit(1)
        }
        .padding(.vertical, 3)
    }

    private func syncSummary(_ instance: CodexInstance) -> some View {
        let items: [(String, Bool, String)] = [
            ("bubble.left.and.bubble.right", instance.syncWithMainAccount, "对话"),
            ("point.3.connected.trianglepath.dotted", instance.syncMainMCPServers, "MCP"),
            ("sparkles", instance.syncMainSkills, "Skills"),
            ("puzzlepiece.extension", instance.syncMainPlugins, "插件")
        ]
        return HStack(spacing: 7) {
            ForEach(items.indices, id: \.self) { index in
                let (symbol, enabled, label) = items[index]
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(enabled ? Palette.accent : Palette.dim.opacity(0.48))
                    .help("\(label)\(enabled ? "已同步" : "未同步")")
                    .accessibilityLabel("\(label)\(enabled ? "已同步" : "未同步")")
            }
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func launchControl(_ instance: CodexInstance) -> some View {
        let running = model.isRunning(instance)
        let busy = model.busy.contains(instance.id)
        Button {
            if running { model.stop(instance) } else { model.launch(instance) }
        } label: {
            if busy {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: running ? "stop.fill" : "play.fill")
                    .font(.system(size: 10, weight: .semibold))
            }
        }
        .buttonStyle(.bordered)
        .tint(running ? Palette.muted : Palette.button)
        .controlSize(.small)
        .help(running ? "退出 Codex" : "启动 Codex")
        .accessibilityLabel(running ? "退出 \(instance.name)" : "启动 \(instance.name)")
        .disabled(busy || (!running && model.officialURL == nil))
    }

    @ViewBuilder
    private func instanceActions(_ instance: CodexInstance) -> some View {
        Button("编辑设置…") { model.editor = .instance(instance) }
        Button("克隆实例") { model.duplicate(instance) }
        Button("在访达中显示数据目录") { revealFolder(instance) }
        Button("复制实例名称") { copy(instance.name, notice: "实例名称已复制") }
        Divider()
        Button(role: .destructive) { model.deleteInstance(instance) } label: {
            Label("删除实例", systemImage: "trash")
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("还没有 Codex 实例", systemImage: "macwindow.on.rectangle")
        } description: {
            Text("创建隔离的工作环境，为每个窗口配置账号和模型。")
        } actions: {
            Button("创建第一个实例") { model.editor = .instance(nil) }
                .buttonStyle(.borderedProminent)
                .tint(Palette.button)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.panel, in: RoundedRectangle(cornerRadius: 12))
    }

    private var noSearchResults: some View {
        ContentUnavailableView.search(text: search)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.panel, in: RoundedRectangle(cornerRadius: 12))
    }

    private func revealFolder(_ instance: CodexInstance) {
        NSWorkspace.shared.activateFileViewerSelecting([model.instanceRoot(instance)])
    }

    private func copy(_ value: String, notice: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        model.showNotice(notice)
    }
}

private struct InstanceInspector: View {
    let instance: CodexInstance
    @ObservedObject var model: ManagerViewModel

    private var profile: ProviderProfile? { model.provider(for: instance) }
    private var root: URL { model.instanceRoot(instance) }
    private var running: Bool { model.isRunning(instance) }

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(instance.name)
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(2)
                    StatusPill(
                        text: model.statusMessages[instance.id] ?? (running ? "运行中" : "已停止"),
                        running: running,
                        loading: model.busy.contains(instance.id)
                    )
                }
                Spacer(minLength: 0)
                Button {
                    model.editor = .instance(instance)
                } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .buttonStyle(.borderless)
                .help("编辑实例设置")
            }

            Divider().overlay(Palette.line)

            detailRow(title: "账号", value: profile?.name ?? "Codex 官方登录")
            detailRow(title: "模型", value: profile?.model.isEmpty == false ? profile!.model : "默认模型")

            VStack(alignment: .leading, spacing: 6) {
                Text("实例数据目录")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Palette.dim)
                Text(root.path)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Palette.muted)
                    .textSelection(.enabled)
                    .lineLimit(3)
                    .truncationMode(.middle)
                HStack(spacing: 8) {
                    Button("在访达中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([root])
                    }
                    .buttonStyle(.borderless)
                    Button("复制路径") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(root.path, forType: .string)
                        model.showNotice("数据目录路径已复制")
                    }
                    .buttonStyle(.borderless)
                }
                .font(.system(size: 11, weight: .medium))
            }

            if let workspacePath = instance.workspacePath, !workspacePath.isEmpty {
                detailRow(title: "上次工作区", value: URL(fileURLWithPath: workspacePath).path)
            }

            Divider().overlay(Palette.line)

            VStack(alignment: .leading, spacing: 9) {
                Text("共享内容")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Palette.dim)
                syncLine("实时共享对话", enabled: instance.syncWithMainAccount)
                syncLine("MCP 服务器", enabled: instance.syncMainMCPServers)
                syncLine("Skills 目录", enabled: instance.syncMainSkills)
                syncLine("插件目录", enabled: instance.syncMainPlugins)
            }

            Spacer(minLength: 4)

            Button {
                if running { model.stop(instance) } else { model.launch(instance) }
            } label: {
                Label(running ? "退出 Codex" : "启动 Codex", systemImage: running ? "stop.fill" : "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .tint(running ? Palette.muted : Palette.button)
            .disabled(model.busy.contains(instance.id) || (!running && model.officialURL == nil))

            Menu {
                Button("克隆实例") { model.duplicate(instance) }
                Divider()
                Button(role: .destructive) { model.deleteInstance(instance) } label: {
                    Label("删除实例", systemImage: "trash")
                }
            } label: {
                Label("更多操作", systemImage: "ellipsis")
                    .frame(maxWidth: .infinity)
            }
            .menuStyle(.borderlessButton)
        }
        .padding(17)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(Palette.panel)
    }

    private func detailRow(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Palette.dim)
            Text(value)
                .font(.system(size: 11))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .textSelection(.enabled)
        }
    }

    private func syncLine(_ title: String, enabled: Bool) -> some View {
        HStack(spacing: 7) {
            Image(systemName: enabled ? "checkmark.circle.fill" : "minus.circle")
                .foregroundStyle(enabled ? Palette.accent : Palette.dim)
            Text(title).foregroundStyle(enabled ? .primary : Palette.muted)
            Spacer(minLength: 0)
        }
        .font(.system(size: 11))
    }
}

struct StatusPill: View {
    let text: String
    var running = false
    var loading = false

    var body: some View {
        HStack(spacing: 6) {
            if loading {
                ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 7, height: 7)
            } else {
                Circle().fill(running ? Palette.mint : Palette.dim).frame(width: 5, height: 5)
            }
            Text(text)
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(running ? Palette.mint : Palette.muted)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background((running ? Palette.mint : Palette.dim).opacity(0.09), in: Capsule())
    }
}
