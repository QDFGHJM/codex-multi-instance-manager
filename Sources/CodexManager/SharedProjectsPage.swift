import AppKit
import SwiftUI

struct SharedProjectsPage: View {
    @ObservedObject var model: ManagerViewModel
    @State private var search = ""

    private var sortedProjects: [SharedProjectFolder] {
        model.state.sharedProjects.sorted {
            let leftCategory = $0.category.trimmingCharacters(in: .whitespacesAndNewlines)
            let rightCategory = $1.category.trimmingCharacters(in: .whitespacesAndNewlines)
            if leftCategory != rightCategory { return leftCategory.localizedCaseInsensitiveCompare(rightCategory) == .orderedAscending }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    private var filteredProjects: [SharedProjectFolder] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return sortedProjects }
        return sortedProjects.filter {
            $0.name.localizedCaseInsensitiveContains(query)
                || $0.url.path.localizedCaseInsensitiveContains(query)
                || $0.category.localizedCaseInsensitiveContains(query)
        }
    }

    private var categories: [String] {
        Array(Set(filteredProjects.map(\.category))).sorted {
            let left = $0.isEmpty ? "未分类" : $0
            let right = $1.isEmpty ? "未分类" : $1
            return left.localizedCaseInsensitiveCompare(right) == .orderedAscending
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageTitle(title: "共享项目", subtitle: "按分类管理项目，并把同一文件夹分配给多个 Codex 实例。") {
                Button { model.discoverMainProjects() } label: {
                    Label("发现主账号项目", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                Button(action: addFolder) {
                    Label("添加文件夹", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent).tint(Palette.button)
            }

            if model.state.sharedProjects.isEmpty {
                emptyState
            } else if filteredProjects.isEmpty {
                ContentUnavailableView.search(text: search)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(categories, id: \.self) { category in
                        Section(category.isEmpty ? "未分类" : category) {
                            ForEach(filteredProjects.filter { $0.category == category }) { project in
                                SharedProjectRow(project: project, model: model)
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .searchable(text: $search, prompt: "搜索项目或路径")
                .accessibilityIdentifier("projects.list")
            }
        }
        .padding(.horizontal, 25)
        .padding(.top, 24)
        .padding(.bottom, 18)
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("还没有共享项目", systemImage: "folder.badge.questionmark")
        } description: {
            Text("发现 Codex 主账号里的项目，或添加本机文件夹。")
        } actions: {
            HStack {
                Button("发现主账号项目") { model.discoverMainProjects() }
                    .buttonStyle(.bordered)
                Button("添加文件夹…", action: addFolder)
                    .buttonStyle(.borderedProminent).tint(Palette.button)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func addFolder() {
        let panel = NSOpenPanel()
        panel.title = "添加共享项目文件夹"
        panel.message = "选择项目目录。管理器不会复制、移动或删除其中的文件。"
        panel.prompt = "添加项目"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            model.addSharedProject(at: url)
        }
    }
}

private struct SharedProjectRow: View {
    let project: SharedProjectFolder
    @ObservedObject var model: ManagerViewModel

    private let suggestedCategories = ["工作", "个人", "实验"]

    private var availableInstances: [CodexInstance] { model.state.instances }

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: "folder.fill")
                .font(.system(size: 16))
                .foregroundStyle(Palette.accent)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                Text(project.name).font(.system(size: 13, weight: .semibold))
                Text(project.url.path)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Palette.muted)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Menu {
                    if availableInstances.isEmpty {
                        Text("请先创建一个 Codex 实例")
                    } else {
                        ForEach(availableInstances) { instance in
                            Button {
                                model.openProject(project, in: instance)
                            } label: {
                                Label("在「\(instance.name)」中打开", systemImage: "macwindow")
                            }
                            .disabled(model.isRunning(instance) || model.busy.contains(instance.id))
                        }
                    }
            } label: {
                Label("在实例中打开", systemImage: "arrow.up.right.square")
            }
            .menuStyle(.borderlessButton)
            .buttonStyle(.borderedProminent).tint(Palette.button)
            .fixedSize()
            .disabled(availableInstances.isEmpty)

            Menu {
                    Menu("项目分类") {
                        ForEach(suggestedCategories, id: \.self) { category in
                            Button {
                                model.setProjectCategory(project, category: category)
                            } label: {
                                if project.category == category {
                                    Label(category, systemImage: "checkmark")
                                } else {
                                    Text(category)
                                }
                            }
                        }
                        Button("自定义分类…", action: editCategory)
                        if !project.category.isEmpty {
                            Button("清除分类") { model.setProjectCategory(project, category: "") }
                        }
                    }
                    Divider()
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([project.url])
                    } label: { Label("在访达中显示", systemImage: "folder") }
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(project.url.path, forType: .string)
                        model.showNotice("项目路径已复制")
                    } label: { Label("复制项目路径", systemImage: "doc.on.doc") }
                    Divider()
                    Button(role: .destructive) { model.removeSharedProject(project) } label: {
                        Label("从列表移除", systemImage: "minus.circle")
                    }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .help("更多项目操作")
            .fixedSize()
        }

        .padding(.vertical, 3)
        .help("项目文件夹保留在原路径。多个窗口的文件修改会互相可见。")
    }

    private func editCategory() {
        let alert = NSAlert()
        alert.messageText = "设置项目分类"
        alert.informativeText = "分类会显示在共享项目列表中。"
        let field = NSTextField(string: project.category)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        model.setProjectCategory(project, category: field.stringValue)
    }
}
