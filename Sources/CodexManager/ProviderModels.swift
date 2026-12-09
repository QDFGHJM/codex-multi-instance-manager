import Foundation
import Security

/// A Codex Responses-compatible API endpoint and the model to use with it.
/// API keys are deliberately excluded from this persisted value.
struct ProviderProfile: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    var baseURL: String
    var model: String
    var notes: String
    var website: String
    var models: [String]
    var agentModel: String
    var agentReasoning: String
    var agentThreads: Int?

    init(
        id: UUID = UUID(),
        name: String = "",
        baseURL: String = "",
        model: String = "",
        notes: String = "",
        website: String = "",
        models: [String] = [],
        agentModel: String = "",
        agentReasoning: String = "",
        agentThreads: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.baseURL = baseURL
        self.model = model
        self.notes = notes
        self.website = website
        self.models = models
        self.agentModel = agentModel
        self.agentReasoning = agentReasoning
        self.agentThreads = agentThreads
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, baseURL, model, notes, website, models
        case agentModel, agentReasoning, agentThreads
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        baseURL = try container.decodeIfPresent(String.self, forKey: .baseURL) ?? ""
        model = try container.decodeIfPresent(String.self, forKey: .model) ?? ""
        notes = try container.decodeIfPresent(String.self, forKey: .notes) ?? ""
        website = try container.decodeIfPresent(String.self, forKey: .website) ?? ""
        models = try container.decodeIfPresent([String].self, forKey: .models) ?? []
        agentModel = try container.decodeIfPresent(String.self, forKey: .agentModel) ?? ""
        agentReasoning = try container.decodeIfPresent(String.self, forKey: .agentReasoning) ?? ""
        agentThreads = try container.decodeIfPresent(Int.self, forKey: .agentThreads)
    }
}

/// An independently configured Codex GUI installation.
struct CodexInstance: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    var providerID: UUID?
    var syncWithMainAccount: Bool
    var syncMainMCPServers: Bool
    var syncMainSkills: Bool
    var syncMainPlugins: Bool
    var workspacePath: String?
    /// TOML settings that are not managed by the provider editor.
    var defaultConfig: String

    init(
        id: UUID = UUID(),
        name: String = "Codex",
        providerID: UUID? = nil,
        defaultConfig: String = "",
        syncWithMainAccount: Bool = false,
        syncMainMCPServers: Bool = false,
        syncMainSkills: Bool = true,
        syncMainPlugins: Bool = false,
        workspacePath: String? = nil
    ) {
        self.id = id
        self.name = name
        self.providerID = providerID
        self.defaultConfig = defaultConfig
        self.syncWithMainAccount = syncWithMainAccount
        self.syncMainMCPServers = syncMainMCPServers
        self.syncMainSkills = syncMainSkills
        self.syncMainPlugins = syncMainPlugins
        self.workspacePath = workspacePath
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, providerID, defaultConfig, syncWithMainAccount
        case syncMainMCPServers, syncMainSkills, syncMainPlugins, workspacePath
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? "Codex"
        providerID = try container.decodeIfPresent(UUID.self, forKey: .providerID)
        defaultConfig = try container.decodeIfPresent(String.self, forKey: .defaultConfig) ?? ""
        syncWithMainAccount = try container.decodeIfPresent(Bool.self, forKey: .syncWithMainAccount) ?? false
        syncMainMCPServers = try container.decodeIfPresent(Bool.self, forKey: .syncMainMCPServers) ?? false
        syncMainSkills = try container.decodeIfPresent(Bool.self, forKey: .syncMainSkills) ?? true
        syncMainPlugins = try container.decodeIfPresent(Bool.self, forKey: .syncMainPlugins) ?? false
        workspacePath = try container.decodeIfPresent(String.self, forKey: .workspacePath)
    }
}

struct ManagerState: Codable, Equatable {
    var instances: [CodexInstance]
    var providers: [ProviderProfile]
    var sharedProjects: [SharedProjectFolder]

    init(
        instances: [CodexInstance] = [],
        providers: [ProviderProfile] = [],
        sharedProjects: [SharedProjectFolder] = []
    ) {
        self.instances = instances
        self.providers = providers
        self.sharedProjects = sharedProjects
    }

    private enum CodingKeys: String, CodingKey {
        case instances, providers, sharedProjects
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        instances = try container.decodeIfPresent([CodexInstance].self, forKey: .instances) ?? []
        providers = try container.decodeIfPresent([ProviderProfile].self, forKey: .providers) ?? []
        sharedProjects = try container.decodeIfPresent([SharedProjectFolder].self, forKey: .sharedProjects) ?? []
    }
}

/// A user-added local project root that can be opened by any managed instance.
/// Project contents stay at their original path and are never copied by the manager.
struct SharedProjectFolder: Codable, Equatable, Identifiable, Sendable {
    var name: String
    var path: String
    var category: String

    init(name: String, path: String, category: String = "") {
        self.name = name
        self.path = path
        self.category = category
    }

    private enum CodingKeys: String, CodingKey {
        case name, path, category
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        path = try container.decode(String.self, forKey: .path)
        category = try container.decodeIfPresent(String.self, forKey: .category) ?? ""
    }

    var id: String { URL(fileURLWithPath: path).standardizedFileURL.path }
    var url: URL { URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL }
}

struct InstancePaths: Equatable {
    let root: URL
    let codexHome: URL
    let userData: URL
}

struct ProviderImport: Identifiable {
    let profile: ProviderProfile
    let key: String?
    let sourceProviderID: String?

    var id: UUID { profile.id }

    init(profile: ProviderProfile, key: String?, sourceProviderID: String? = nil) {
        self.profile = profile
        self.key = key
        self.sourceProviderID = sourceProviderID
    }
}

struct ProviderProbe {
    let models: [String]
    let milliseconds: Int
}

struct ProviderResponseProbe {
    let response: String
    let milliseconds: Int
}

enum ProviderStoreError: LocalizedError {
    case invalidProviderName
    case invalidBaseURL(String)
    case invalidModel
    case invalidReasoningEffort
    case invalidThreadCount
    case duplicateIdentifiers
    case invalidConfiguration(String)
    case noImportableProviders
    case unsupportedImport(String)
    case httpStatus(Int)
    case malformedResponse
    case missingResponseText
    case keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .invalidProviderName:
            return "供应商名称不能为空。"
        case .invalidBaseURL(let value):
            return "API 请求地址必须是有效的 HTTP 或 HTTPS URL，不能包含账号密码或查询参数。\n\(value)"
        case .invalidModel:
            return "默认模型名称不能为空。"
        case .invalidReasoningEffort:
            return "推理强度只能是 none、minimal、low、medium、high、xhigh、max 或 ultra。"
        case .invalidThreadCount:
            return "子代理并发数量必须介于 1 到 64 之间。"
        case .duplicateIdentifiers:
            return "实例或供应商 ID 重复。"
        case .invalidConfiguration(let reason):
            return "Codex TOML 配置有误。\n\(reason)"
        case .noImportableProviders:
            return "文件中没有可导入的 Codex 供应商。"
        case .unsupportedImport(let reason):
            return "不支持此导入文件。\n\(reason)"
        case .httpStatus(let code):
            return "供应商返回 HTTP \(code)。"
        case .malformedResponse:
            return "供应商响应中没有可读取的模型列表。"
        case .missingResponseText:
            return "供应商返回了成功状态，但 Responses 结果中没有可读取的文本。"
        case .keychain(let status):
            return "钥匙串操作失败，错误代码 \(status)。"
        }
    }
}
