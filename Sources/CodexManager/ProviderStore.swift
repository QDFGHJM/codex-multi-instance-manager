import CryptoKit
import Foundation
import Security
import SQLite3

/// Persists provider metadata separately from API keys and prepares an isolated
/// Codex home for each GUI instance.
final class ProviderStore {
    let rootURL: URL
    private let fileManager: FileManager
    private let keychainService = "local.codex.manager.provider-keys"
    private let fileLock = NSLock()

    init(
        rootURL: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Codex Manager", isDirectory: true),
        fileManager: FileManager = .default
    ) {
        self.rootURL = rootURL
        self.fileManager = fileManager
    }

    private var stateURL: URL {
        rootURL.appendingPathComponent("manager-state.json")
    }

    func load() throws -> ManagerState {
        fileLock.lock()
        defer { fileLock.unlock() }
        guard fileManager.fileExists(atPath: stateURL.path) else { return ManagerState() }
        do {
            let data = try Data(contentsOf: stateURL)
            let state = try JSONDecoder().decode(ManagerState.self, from: data)
            try Self.validateIdentifiers(state)
            return state
        } catch let error as ProviderStoreError {
            throw error
        } catch {
            throw ProviderStoreError.unsupportedImport("管理器配置无法读取。\n\(error.localizedDescription)")
        }
    }

    func save(_ state: ManagerState) throws {
        try Self.validateIdentifiers(state)
        for profile in state.providers {
            try Self.validate(profile: profile)
        }
        for instance in state.instances {
            try Self.validate(configuration: instance.defaultConfig)
        }

        fileLock.lock()
        defer { fileLock.unlock() }
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try Self.writePrivate(try encoder.encode(state), to: stateURL)
    }

    func key(for providerID: UUID) throws -> String? {
        var query = Self.keychainQuery(service: keychainService, account: providerID.uuidString)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else {
            throw ProviderStoreError.keychain(status)
        }
        return value
    }

    func hasKey(for providerID: UUID) throws -> Bool {
        try key(for: providerID).map { !$0.isEmpty } ?? false
    }

    func setKey(_ key: String, for providerID: UUID) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            try removeKey(for: providerID)
            return
        }
        let query = Self.keychainQuery(service: keychainService, account: providerID.uuidString)
        let update = [kSecValueData as String: Data(trimmed.utf8)] as CFDictionary
        let status = SecItemUpdate(query as CFDictionary, update)
        if status == errSecItemNotFound {
            var insert = query
            insert[kSecValueData as String] = Data(trimmed.utf8)
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(insert as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw ProviderStoreError.keychain(addStatus) }
        } else if status != errSecSuccess {
            throw ProviderStoreError.keychain(status)
        }
    }

    func removeKey(for providerID: UUID) throws {
        let status = SecItemDelete(Self.keychainQuery(service: keychainService, account: providerID.uuidString) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ProviderStoreError.keychain(status)
        }
    }

    /// Removes only manager-owned API credentials after their Keychain entry is gone.
    /// A running Codex process is checked by the caller before invoking this method.
    func removeManagedAPICredentialsIfKeyMissing(instanceID: UUID) throws {
        let paths = paths(for: instanceID)
        let markerURL = paths.codexHome.appendingPathComponent(".codex-manager-auth.json")
        let authURL = paths.codexHome.appendingPathComponent("auth.json")
        guard let markerData = try? Data(contentsOf: markerURL),
              let marker = try? JSONDecoder().decode(ManagedAuthMarker.self, from: markerData),
              let providerID = UUID(uuidString: marker.providerID),
              try !hasKey(for: providerID),
              let authData = try? Data(contentsOf: authURL),
              marker.identifiesManager(authData: authData),
              Self.isCodexAPIKeyAuth(data: authData) else {
            return
        }
        try fileManager.removeItem(at: authURL)
        try fileManager.removeItem(at: markerURL)
    }

    func removeProvider(_ providerID: UUID, from state: inout ManagerState) throws {
        var replacement = state
        replacement.providers.removeAll { $0.id == providerID }
        for index in replacement.instances.indices where replacement.instances[index].providerID == providerID {
            replacement.instances[index].providerID = nil
        }
        let oldKey = try key(for: providerID)
        try removeKey(for: providerID)
        do {
            try save(replacement)
        } catch {
            if let oldKey { try? setKey(oldKey, for: providerID) }
            throw error
        }
        state = replacement
    }

    func removeInstance(_ instanceID: UUID, from state: inout ManagerState) throws {
        var replacement = state
        replacement.instances.removeAll { $0.id == instanceID }
        let paths = paths(for: instanceID)
        let tombstone = paths.root.deletingLastPathComponent()
            .appendingPathComponent(".delete-\(instanceID.uuidString.lowercased())", isDirectory: true)
        let hasRoot = fileManager.fileExists(atPath: paths.root.path)
        if hasRoot {
            if fileManager.fileExists(atPath: tombstone.path) { try fileManager.removeItem(at: tombstone) }
            try fileManager.moveItem(at: paths.root, to: tombstone)
        }
        do {
            try save(replacement)
        } catch {
            if hasRoot { try? fileManager.moveItem(at: tombstone, to: paths.root) }
            throw error
        }
        state = replacement
        if fileManager.fileExists(atPath: tombstone.path) {
            try fileManager.removeItem(at: tombstone)
        }
    }

    func paths(for instanceID: UUID) -> InstancePaths {
        let root = rootURL.appendingPathComponent("instances", isDirectory: true)
            .appendingPathComponent(instanceID.uuidString.lowercased(), isDirectory: true)
        return InstancePaths(
            root: root,
            codexHome: root.appendingPathComponent("codex", isDirectory: true),
            userData: root.appendingPathComponent("app-data", isDirectory: true)
        )
    }

    /// Writes the instance's config and returns only the environment needed by
    /// the launched Codex process. The API key remains in Keychain until launch.
    func prepare(instance: CodexInstance, provider: ProviderProfile?) throws -> [String: String] {
        let paths = paths(for: instance.id)
        try Self.validate(configuration: instance.defaultConfig)
        if let provider { try Self.validate(profile: provider) }
        if instance.providerID != nil && provider == nil {
            throw ProviderStoreError.invalidConfiguration("此实例关联的供应商不存在。")
        }
        if let providerID = instance.providerID, let provider, provider.id != providerID {
            throw ProviderStoreError.invalidConfiguration("所选供应商与当前实例的关联不一致。")
        }
        try fileManager.createDirectory(at: paths.codexHome, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: paths.userData, withIntermediateDirectories: true)

        let primaryHome = Self.primaryCodexHome()
        let needsPrimaryConfiguration = instance.syncWithMainAccount || instance.syncMainMCPServers || instance.syncMainPlugins
        let primaryConfiguration = needsPrimaryConfiguration
            ? try Self.primaryConfiguration(primaryHome: primaryHome)
            : ""
        let sqliteHome: URL
        let providerID: String
        let primarySettings: PrimarySettings?
        if instance.syncWithMainAccount {
            let settings = try Self.primarySettings(configuration: primaryConfiguration)
            guard settings.providerID == "openai" || provider != nil else {
                throw ProviderStoreError.invalidConfiguration(
                    "主账号使用自定义供应商「\(settings.providerID)」。要共享对话，此实例需要选择一个 API 供应商。"
                )
            }
            primarySettings = settings
            // Shared threads keep the main account's provider ID. Each clone
            // can route that ID through its own API endpoint and credentials.
            providerID = settings.providerID
            sqliteHome = primaryHome
        } else {
            sqliteHome = paths.codexHome
            providerID = "codex-manager"
            primarySettings = nil
        }
        let sharedProviderIDs: [String]
        if instance.syncWithMainAccount, provider != nil {
            guard !["ollama", "lmstudio"].contains(providerID) else {
                throw ProviderStoreError.invalidConfiguration(
                    "主账号当前供应商「\(providerID)」不能映射到此 API 实例。"
                )
            }
            sharedProviderIDs = try primaryConversationProviderIDs(in: primaryHome)
        } else {
            sharedProviderIDs = []
        }

        let defaults = Self.addSharedMainConfiguration(
            to: instance.defaultConfig,
            primaryConfiguration: primaryConfiguration,
            syncMCPServers: instance.syncMainMCPServers,
            syncPlugins: instance.syncMainPlugins
        )
        let useOpenAIBaseURL = instance.syncWithMainAccount && provider != nil
        let config = try Self.makeConfig(
            defaults: defaults,
            provider: provider,
            providerID: providerID,
            defaultModel: primarySettings?.model,
            useOpenAIBaseURL: useOpenAIBaseURL,
            additionalProviderIDs: sharedProviderIDs
        )
        try disableMainAccountSync(paths: paths)
        try configureSharedResourceDirectory("skills", enabled: instance.syncMainSkills, paths: paths, primaryHome: primaryHome)
        try configureSharedResourceDirectory("plugins", enabled: instance.syncMainPlugins, paths: paths, primaryHome: primaryHome)
        try Self.writePrivate(Data(config.utf8), to: paths.codexHome.appendingPathComponent("config.toml"))
        try fileManager.createDirectory(
            at: sqliteHome,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var environment = [
            "CODEX_HOME": paths.codexHome.path,
            "CODEX_ELECTRON_USER_DATA_PATH": paths.userData.path,
            "CODEX_SQLITE_HOME": sqliteHome.path
        ]
        if let provider, let key = try key(for: provider.id) {
            try Self.installManagedAPICredentials(
                key,
                providerID: provider.id,
                paths: paths,
                sqliteHome: instance.syncWithMainAccount ? paths.codexHome : sqliteHome
            )
            if !useOpenAIBaseURL || providerID != "openai" {
                environment["CODEX_MANAGER_PROVIDER_API_KEY"] = key
            }
        } else {
            try Self.removeManagedAPICredentials(paths: paths)
        }
        return environment
    }

    func validate(profile: ProviderProfile) throws {
        try Self.validate(profile: profile)
    }

    func validate(key: String) throws {
        try Self.validateAPIKey(key)
    }

    private static func validateAPIKey(_ key: String) throws {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !key.contains("\n"), !key.contains("\r") else {
            throw ProviderStoreError.invalidConfiguration("API Key 不能为空或包含换行符。")
        }
    }

    /// Imports this manager's JSON bundle, CC Switch JSON settings, Codex
    /// config.toml, or a CC Switch SQL backup. If authURL is supplied, its
    /// Codex auth.json is read without modifying the source files.
    func importProviders(from url: URL, authURL: URL? = nil) throws -> [ProviderImport] {
        if let size = (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue,
           size > 128 * 1024 * 1024 {
            throw ProviderStoreError.unsupportedImport("导入文件超过 128 MB。")
        }
        let data = try Data(contentsOf: url)
        let ext = url.pathExtension.lowercased()
        var providers: [ProviderImport]
        var authProfileID: UUID?
        if ext == "toml" {
            let configuration = String(decoding: data, as: UTF8.self)
            try Self.validate(configuration: configuration)
            let parsed = Self.parseTOMLConfig(configuration)
            providers = try Self.importCodexConfig(parsed)
            if let active = parsed.activeProvider {
                authProfileID = providers.first(where: { $0.sourceProviderID == active })?.id
            } else if providers.count == 1 {
                authProfileID = providers.first?.id
            }
        } else if ext == "sql" {
            providers = try Self.importCCSwitchSQL(String(decoding: data, as: UTF8.self))
        } else {
            providers = try Self.importJSON(data)
        }
        if authProfileID == nil && providers.count == 1 {
            authProfileID = providers.first?.id
        }
        if let authURL {
            guard let authProfileID else {
                throw ProviderStoreError.unsupportedImport("请在 config.toml 中明确指定 model_provider，再导入对应的 auth.json。")
            }
            let authData = try Data(contentsOf: authURL)
            let auth = try JSONSerialization.jsonObject(with: authData)
            let key = Self.apiKey(from: auth)
            if let key, !key.isEmpty {
                try validate(key: key)
                providers = providers.map { item in
                    item.id == authProfileID ? ProviderImport(profile: item.profile, key: item.key ?? key, sourceProviderID: item.sourceProviderID) : item
                }
            } else {
                throw ProviderStoreError.unsupportedImport("所选 auth.json 未包含可导入的 API Key。")
            }
        }
        guard !providers.isEmpty else { throw ProviderStoreError.noImportableProviders }
        return providers
    }

    /// Writes a portable JSON backup containing provider metadata.
    func exportProviders(_ providers: [ProviderProfile], to url: URL) throws {
        for provider in providers { try Self.validate(profile: provider) }
        let payload = ProviderBundle(format: "codex-manager.providers", version: 1, providers: providers)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try Self.writePrivate(try encoder.encode(payload), to: url)
    }

    func fetchModels(profile: ProviderProfile, key: String) async throws -> ProviderProbe {
        try Self.validate(profile: profile)
        try Self.validateAPIKey(key)
        let start = Date()
        var request = URLRequest(url: Self.endpoint(baseURL: profile.baseURL, resource: "models"))
        request.httpMethod = "GET"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 30
        let session = URLSession(configuration: .ephemeral, delegate: ProviderRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ProviderStoreError.malformedResponse }
        guard (200..<300).contains(http.statusCode) else { throw ProviderStoreError.httpStatus(http.statusCode) }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = object["data"] as? [[String: Any]] else {
            throw ProviderStoreError.malformedResponse
        }
        let models = rows.compactMap { $0["id"] as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .sorted()
        guard !models.isEmpty else { throw ProviderStoreError.malformedResponse }
        return ProviderProbe(models: models, milliseconds: Int(Date().timeIntervalSince(start) * 1000))
    }

    /// Sends one explicitly requested, short Responses API completion. This may
    /// be billable according to the selected provider's pricing.
    func testResponses(profile: ProviderProfile, key: String) async throws -> ProviderResponseProbe {
        try Self.validate(profile: profile)
        guard !profile.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ProviderStoreError.invalidModel
        }
        try validate(key: key)
        let start = Date()
        var request = URLRequest(url: Self.endpoint(baseURL: profile.baseURL, resource: "responses"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 60
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": profile.model,
            "input": "Reply only with OK.",
            "max_output_tokens": 16
        ])
        let session = URLSession(configuration: .ephemeral, delegate: ProviderRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ProviderStoreError.malformedResponse }
        guard (200..<300).contains(http.statusCode) else { throw ProviderStoreError.httpStatus(http.statusCode) }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderStoreError.malformedResponse
        }
        let answer = (object["output_text"] as? String).map { $0 } ?? (object["output"] as? [[String: Any]] ?? []).flatMap { item -> [String] in
            (item["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
        }.joined()
        guard !answer.isEmpty else { throw ProviderStoreError.missingResponseText }
        return ProviderResponseProbe(response: answer, milliseconds: Int(Date().timeIntervalSince(start) * 1000))
    }
}

private struct ProviderBundle: Codable {
    let format: String
    let version: Int
    let providers: [ProviderProfile]
}

private final class ProviderRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private extension ProviderStore {
    static func validateIdentifiers(_ state: ManagerState) throws {
        let instanceIDs = state.instances.map(\.id)
        let providerIDs = state.providers.map(\.id)
        guard Set(instanceIDs).count == instanceIDs.count,
              Set(providerIDs).count == providerIDs.count else {
            throw ProviderStoreError.duplicateIdentifiers
        }
        let providers = Set(providerIDs)
        for instance in state.instances {
            if let providerID = instance.providerID, !providers.contains(providerID) {
                throw ProviderStoreError.invalidConfiguration("有实例关联了不存在的 API 供应商。")
            }
        }
    }

    static func validate(profile: ProviderProfile) throws {
        guard !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ProviderStoreError.invalidProviderName
        }
        guard let url = URLComponents(string: profile.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil,
              (scheme == "https" || host == "localhost" || host == "127.0.0.1" || host == "::1") else {
            throw ProviderStoreError.invalidBaseURL(profile.baseURL)
        }
        if !profile.agentReasoning.isEmpty && !["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"].contains(profile.agentReasoning) {
            throw ProviderStoreError.invalidReasoningEffort
        }
        if let count = profile.agentThreads, !(1...64).contains(count) {
            throw ProviderStoreError.invalidThreadCount
        }
    }

    static func validate(configuration: String) throws {
        guard !configuration.contains("\0") else {
            throw ProviderStoreError.invalidConfiguration("配置不能包含 NUL 字符。")
        }
        guard !configuration.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        if let executable = bundledCodexCLI() {
            if try validateWithCodexCLI(configuration, executable: executable) {
                return
            }
        }

        // macOS ships Python 3.9, so tomllib is preferred when another supported
        // Python 3.11+ is available. The lexical fallback still rejects broken
        // quotes and table headers on systems without it.
        let pythonPaths = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
        for path in pythonPaths where FileManager.default.isExecutableFile(atPath: path) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["-c", "import sys, tomllib; tomllib.loads(sys.stdin.read())"]
            let input = Pipe()
            let output = Pipe()
            process.standardInput = input
            process.standardError = output
            do {
                try process.run()
                input.fileHandleForWriting.write(Data(configuration.utf8))
                try input.fileHandleForWriting.close()
                process.waitUntilExit()
                if process.terminationStatus == 0 { return }
                let diagnostic = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                if diagnostic.contains("No module named 'tomllib'") { continue }
                throw ProviderStoreError.invalidConfiguration(diagnostic.trimmingCharacters(in: .whitespacesAndNewlines))
            } catch let error as ProviderStoreError {
                throw error
            } catch {
                continue
            }
        }
        try lexicalTOMLCheck(configuration)
    }

    static func bundledCodexCLI() -> URL? {
        let fileManager = FileManager.default
        let applications = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        ]
        for directory in applications {
            for appName in ["Codex.app", "ChatGPT.app"] {
                let appURL = directory.appendingPathComponent(appName, isDirectory: true)
                guard let bundle = Bundle(url: appURL), bundle.bundleIdentifier == "com.openai.codex" else { continue }
                let executable = appURL.appendingPathComponent("Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")
                if fileManager.isExecutableFile(atPath: executable.path) { return executable }
            }
        }
        return nil
    }

    static func validateWithCodexCLI(_ configuration: String, executable: URL) throws -> Bool {
        let temporaryHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-manager-config-check-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryHome) }
        try FileManager.default.createDirectory(at: temporaryHome, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let configFile = temporaryHome.appendingPathComponent("config.toml")
        try writePrivate(Data(configuration.utf8), to: configFile)

        let process = Process()
        process.executableURL = executable
        process.arguments = ["app-server", "--print-startup-config"]
        process.environment = ["CODEX_HOME": temporaryHome.path]
        process.standardOutput = FileHandle.nullDevice
        let errorPipe = Pipe()
        process.standardError = errorPipe
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return false
        }
        guard process.terminationStatus == 0 else {
            let diagnostic = String(decoding: errorPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw ProviderStoreError.invalidConfiguration(diagnostic.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return true
    }

    static func lexicalTOMLCheck(_ text: String) throws {
        var inBasicString = false
        var escaped = false
        var tableNames = Set<String>()
        for (index, rawLine) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = String(rawLine)
            var inLiteral = false
            var commentPosition: String.Index?
            for cursor in line.indices {
                let character = line[cursor]
                if escaped { escaped = false; continue }
                if inBasicString && character == "\\" { escaped = true; continue }
                if !inLiteral && character == "\"" { inBasicString.toggle(); continue }
                if !inBasicString && character == "'" { inLiteral.toggle(); continue }
                if !inBasicString && !inLiteral && character == "#" {
                    commentPosition = cursor
                    break
                }
            }
            if inBasicString || inLiteral {
                // Normal single-line strings may not continue to the next line.
                throw ProviderStoreError.invalidConfiguration("第 \(index + 1) 行字符串没有闭合。")
            }
            let content = commentPosition.map { String(line[..<$0]) } ?? line
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("[") {
                let arrayHeader = trimmed.hasPrefix("[[")
                let closing = arrayHeader ? "]]" : "]"
                guard trimmed.hasSuffix(closing) else {
                    throw ProviderStoreError.invalidConfiguration("第 \(index + 1) 行表名称格式有误。")
                }
                let openingCount = arrayHeader ? 2 : 1
                let name = String(trimmed.dropFirst(openingCount).dropLast(closing.count))
                guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      tableNames.insert(name).inserted || arrayHeader else {
                    throw ProviderStoreError.invalidConfiguration("第 \(index + 1) 行表名重复或为空。")
                }
            } else if !trimmed.isEmpty && !trimmed.contains("=") {
                throw ProviderStoreError.invalidConfiguration("第 \(index + 1) 行不是有效的键值项。")
            }
        }
    }

    static func makeConfig(
        defaults: String,
        provider: ProviderProfile?,
        providerID: String = "codex-manager",
        defaultModel: String? = nil,
        useOpenAIBaseURL: Bool = false,
        additionalProviderIDs: [String] = []
    ) throws -> String {
        let cleaned = try strippingManagedValues(from: defaults)
        var output = ""
        output = "cli_auth_credentials_store = \"file\"\n"
        if let provider {
            if !provider.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                output += "model = \(tomlQuote(provider.model))\n"
            }
        } else if let defaultModel, !defaultModel.isEmpty {
            output += "model = \(tomlQuote(defaultModel))\n"
        }
        output += "model_provider = \(tomlQuote(providerID))\n"
        if useOpenAIBaseURL, let provider {
            output += "openai_base_url = \(tomlQuote(normalizedBaseURL(provider.baseURL)))\n"
        }
        output += "\n"
        output += cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if !output.isEmpty { output += "\n" }
        if let provider {
            let providerIDs = Set([providerID] + additionalProviderIDs)
                .filter { !["openai", "ollama", "lmstudio"].contains($0) }
                .sorted()
            for providerID in providerIDs {
                output += "\n[model_providers.\(tomlQuote(providerID))]\n"
                output += "name = \(tomlQuote(provider.name))\n"
                output += "base_url = \(tomlQuote(normalizedBaseURL(provider.baseURL)))\n"
                output += "env_key = \"CODEX_MANAGER_PROVIDER_API_KEY\"\n"
                output += "wire_api = \"responses\"\n"
                output += "requires_openai_auth = false\n"
            }
        }
        output = insertingManagedTableSettings(
            into: output,
            section: "desktop",
            // Keep the per-instance process on the official application's own
            // icon. Electron applies this preference through the shared app
            // bundle, so forcing `codex-system` here makes launching an
            // instance change the primary Codex/ChatGPT Dock icon as well.
            values: ["\"dock-icon-preference\" = \"app-default\""]
        )
        var agentValues: [String] = []
        if let provider, !provider.agentModel.isEmpty { agentValues.append("default_subagent_model = \(tomlQuote(provider.agentModel))") }
        if let provider, !provider.agentReasoning.isEmpty { agentValues.append("default_subagent_reasoning_effort = \(tomlQuote(provider.agentReasoning))") }
        if let provider, let threads = provider.agentThreads { agentValues.append("max_concurrent_threads_per_session = \(threads)") }
        if !agentValues.isEmpty { output = insertingManagedTableSettings(into: output, section: "agents", values: agentValues) }
        try validate(configuration: output)
        return output
    }

    static func normalizedBaseURL(_ value: String) -> String {
        var url = value.trimmingCharacters(in: .whitespacesAndNewlines)
        while url.hasSuffix("/") { url.removeLast() }
        return url
    }

    static func insertingManagedTableSettings(into source: String, section: String, values: [String]) -> String {
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var output: [String] = []
        var inserted = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            output.append(line)
            if trimmed == "[\(section)]" && !inserted {
                output.append(contentsOf: values)
                inserted = true
            }
        }
        if !inserted {
            if !output.isEmpty && !output.last!.isEmpty { output.append("") }
            output.append("[\(section)]")
            output.append(contentsOf: values)
        }
        return output.joined(separator: "\n")
    }

    static func strippingManagedValues(from source: String) throws -> String {
        var result: [String] = []
        var currentSection = ""
        for line in source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("[") {
                let name = trimmed.dropFirst(trimmed.hasPrefix("[[") ? 2 : 1)
                    .split(separator: "]", maxSplits: 1).first.map(String.init) ?? ""
                currentSection = name.trimmingCharacters(in: .whitespacesAndNewlines)
                if currentSection == "model_providers" || currentSection.hasPrefix("model_providers.") {
                    continue
                }
                result.append(line)
                continue
            }
            let key = trimmed.split(separator: "=", maxSplits: 1).first.map {
                String($0).trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            } ?? ""
            if currentSection.isEmpty && ["model", "model_provider", "openai_base_url", "cli_auth_credentials_store"].contains(key) { continue }
            if currentSection == "desktop" && key == "dock-icon-preference" { continue }
            if currentSection == "agents" && ["default_subagent_model", "default_subagent_reasoning_effort", "max_concurrent_threads_per_session"].contains(key) { continue }
            result.append(line)
        }
        let text = result.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        try validate(configuration: text)
        return text
    }

    static func tomlQuote(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return "\"\(escaped)\""
    }

    static func endpoint(baseURL: String, resource: String) -> URL {
        var components = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))!
        let path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.path = "/" + ([path, resource].filter { !$0.isEmpty }.joined(separator: "/"))
        return components.url!
    }

    static func keychainQuery(service: String, account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func writePrivate(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private struct ManagedAuthMarker: Codable {
        let format: String
        let version: Int
        let providerID: String
        let authDigest: String

        init(providerID: UUID, authData: Data) {
            format = "codex-manager-auth"
            version = 2
            self.providerID = providerID.uuidString.lowercased()
            authDigest = SHA256.hash(data: authData).map { String(format: "%02x", $0) }.joined()
        }

        func identifiesManager(authData: Data) -> Bool {
            let digest = SHA256.hash(data: authData).map { String(format: "%02x", $0) }.joined()
            return format == "codex-manager-auth" && version == 2 && authDigest == digest
        }
    }

    private struct MainAccountSyncMarker: Codable {
        let snapshotID: String
    }

    private struct SharedDirectory {
        let name: String
        let snapshotURL: URL
        let isolatedURL: URL
        let backupURL: URL
    }

    private static func primaryCodexHome() -> URL {
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex", isDirectory: true)
            .standardizedFileURL
    }

    private struct PrimarySettings {
        let providerID: String
        let model: String?
    }

    private static func primaryConfiguration(primaryHome: URL) throws -> String {
        let configURL = primaryHome.appendingPathComponent("config.toml")
        guard FileManager.default.fileExists(atPath: configURL.path) else { return "" }
        return try String(contentsOf: configURL, encoding: .utf8)
    }

    private static func primarySettings(configuration: String) throws -> PrimarySettings {
        let parsed = parseTOMLConfig(configuration)
        let providerID = parsed.activeProvider ?? "openai"
        guard !providerID.isEmpty, !providerID.contains("\n"), !providerID.contains("\r") else {
            throw ProviderStoreError.invalidConfiguration("主账号 config.toml 中的 model_provider 无效。")
        }
        return PrimarySettings(
            providerID: providerID,
            model: parsed.model
        )
    }

    private func primaryConversationProviderIDs(in primaryHome: URL) throws -> [String] {
        let contents = try fileManager.contentsOfDirectory(at: primaryHome, includingPropertiesForKeys: [.isRegularFileKey])
        let databases = contents.compactMap { url -> (Int, URL)? in
            let name = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "sqlite", name.hasPrefix("state_"),
                  let version = Int(name.dropFirst("state_".count)), version >= 0 else { return nil }
            return (version, url)
        }
        guard let databaseURL = databases.max(by: { $0.0 < $1.0 })?.1 else { return [] }

        var database: OpaquePointer?
        let openStatus = sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READONLY, nil)
        guard openStatus == SQLITE_OK, let database else {
            let detail = database.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite \(openStatus)"
            if let database { sqlite3_close(database) }
            throw ProviderStoreError.invalidConfiguration("无法读取主账号对话供应商列表。\n\(detail)")
        }
        defer { sqlite3_close(database) }

        var statement: OpaquePointer?
        let queryStatus = sqlite3_prepare_v2(
            database,
            "SELECT DISTINCT model_provider FROM threads WHERE model_provider IS NOT NULL",
            -1,
            &statement,
            nil
        )
        guard queryStatus == SQLITE_OK, let statement else {
            throw ProviderStoreError.invalidConfiguration(
                "当前 Codex 对话数据库不支持供应商映射。\n\(String(cString: sqlite3_errmsg(database)))"
            )
        }
        defer { sqlite3_finalize(statement) }

        var providerIDs = Set<String>()
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw ProviderStoreError.invalidConfiguration(
                    "无法读取主账号对话供应商。\n\(String(cString: sqlite3_errmsg(database)))"
                )
            }
            guard let text = sqlite3_column_text(statement, 0) else { continue }
            let providerID = String(cString: text)
            guard !providerID.isEmpty, providerID.utf8.count < 512,
                  !providerID.contains("\0"), !providerID.contains("\n"), !providerID.contains("\r") else {
                throw ProviderStoreError.invalidConfiguration("主账号对话中包含无法使用的供应商标识。")
            }
            providerIDs.insert(providerID)
        }
        return providerIDs.sorted()
    }

    private func configureSharedResourceDirectory(
        _ name: String,
        enabled: Bool,
        paths: InstancePaths,
        primaryHome: URL
    ) throws {
        let backupRoot = paths.codexHome.appendingPathComponent(".codex-manager-isolated", isDirectory: true)
        let directory = SharedDirectory(
            name: name,
            snapshotURL: primaryHome.appendingPathComponent(name, isDirectory: true),
            isolatedURL: paths.codexHome.appendingPathComponent(name, isDirectory: true),
            backupURL: backupRoot.appendingPathComponent(name, isDirectory: true)
        )
        if enabled {
            try fileManager.createDirectory(
                at: directory.snapshotURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            if let destination = symlinkDestination(at: directory.isolatedURL) {
                guard destination.path == directory.snapshotURL.standardizedFileURL.path else {
                    throw ProviderStoreError.invalidConfiguration(
                        "实例的 \(name) 目录已指向其他位置，未修改该目录。"
                    )
                }
                return
            }
            if fileManager.fileExists(atPath: directory.isolatedURL.path) {
                guard !fileManager.fileExists(atPath: directory.backupURL.path) else {
                    throw ProviderStoreError.invalidConfiguration(
                        "实例已有保留的 \(name) 备份，未覆盖该目录。"
                    )
                }
                try fileManager.createDirectory(
                    at: directory.backupURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                try fileManager.moveItem(at: directory.isolatedURL, to: directory.backupURL)
            }
            do {
                try fileManager.createSymbolicLink(
                    at: directory.isolatedURL,
                    withDestinationURL: directory.snapshotURL
                )
            } catch {
                if fileManager.fileExists(atPath: directory.backupURL.path),
                   !fileManager.fileExists(atPath: directory.isolatedURL.path) {
                    try? fileManager.moveItem(at: directory.backupURL, to: directory.isolatedURL)
                }
                throw error
            }
            return
        }

        guard let destination = symlinkDestination(at: directory.isolatedURL) else { return }
        guard destination.path == directory.snapshotURL.standardizedFileURL.path else {
            throw ProviderStoreError.invalidConfiguration(
                "实例的 \(name) 符号链接已被更改，已保留现状。"
            )
        }
        try fileManager.removeItem(at: directory.isolatedURL)
        if fileManager.fileExists(atPath: directory.backupURL.path) {
            do {
                try fileManager.moveItem(at: directory.backupURL, to: directory.isolatedURL)
            } catch {
                try? fileManager.createSymbolicLink(
                    at: directory.isolatedURL,
                    withDestinationURL: directory.snapshotURL
                )
                throw error
            }
        }
    }

    private static func addSharedMainConfiguration(
        to defaults: String,
        primaryConfiguration: String,
        syncMCPServers: Bool,
        syncPlugins: Bool
    ) -> String {
        let cleanedDefaults = (try? strippingManagedValues(from: defaults)) ?? defaults
        var sections: [String] = []
        if syncMCPServers {
            sections.append(contentsOf: additionalResourceSections(
                prefix: "mcp_servers",
                primaryConfiguration: primaryConfiguration,
                instanceConfiguration: cleanedDefaults
            ))
        }
        if syncPlugins {
            sections.append(contentsOf: additionalResourceSections(
                prefix: "plugins",
                primaryConfiguration: primaryConfiguration,
                instanceConfiguration: cleanedDefaults
            ))
            sections.append(contentsOf: additionalResourceSections(
                prefix: "marketplaces",
                primaryConfiguration: primaryConfiguration,
                instanceConfiguration: cleanedDefaults
            ))
        }
        guard !sections.isEmpty else { return defaults }
        return defaults.trimmingCharacters(in: .whitespacesAndNewlines)
            + "\n\n"
            + sections.joined(separator: "\n\n")
    }

    private static func additionalResourceSections(
        prefix: String,
        primaryConfiguration: String,
        instanceConfiguration: String
    ) -> [String] {
        let instanceIDs = Set(resourceSections(in: instanceConfiguration, prefix: prefix).map(\.id))
        return resourceSections(in: primaryConfiguration, prefix: prefix)
            .filter { !instanceIDs.contains($0.id) }
            .map(\.text)
    }

    private static func resourceSections(in source: String, prefix: String) -> [(id: String, text: String)] {
        var result: [(id: String, text: String)] = []
        var currentID: String?
        var currentLines: [String] = []

        func appendCurrent() {
            guard let currentID, !currentLines.isEmpty else { return }
            result.append((currentID, currentLines.joined(separator: "\n")))
        }

        for line in source.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if let table = tableName(in: line) {
                let id = resourceID(in: table, prefix: prefix)
                if id != currentID {
                    appendCurrent()
                    currentID = id
                    currentLines = []
                }
            }
            if currentID != nil { currentLines.append(line) }
        }
        appendCurrent()
        return result
    }

    private static func tableName(in line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let header = trimmed.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard header.hasPrefix("["), header.hasSuffix("]") else { return nil }
        let isArray = header.hasPrefix("[[") && header.hasSuffix("]]" )
        let start = isArray ? 2 : 1
        let end = isArray ? 2 : 1
        guard header.count > start + end else { return nil }
        return String(header.dropFirst(start).dropLast(end)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func resourceID(in table: String, prefix: String) -> String? {
        guard table.hasPrefix(prefix + ".") else { return nil }
        let remainder = String(table.dropFirst(prefix.count + 1))
        guard let first = remainder.first else { return nil }
        if first == "\"" || first == "'" {
            let contents = remainder.dropFirst()
            guard let end = contents.firstIndex(of: first) else { return nil }
            return String(contents[..<end])
        }
        return remainder.split(separator: ".", maxSplits: 1).first.map(String.init)
    }

    private func snapshotDirectories(paths: InstancePaths, snapshotHome: URL) -> [SharedDirectory] {
        let backupRoot = paths.codexHome.appendingPathComponent(".codex-manager-isolated", isDirectory: true)
        return ["sessions", "archived_sessions"].map { name in
            SharedDirectory(
                name: name,
                snapshotURL: snapshotHome.appendingPathComponent(name, isDirectory: true),
                isolatedURL: paths.codexHome.appendingPathComponent(name, isDirectory: true),
                backupURL: backupRoot.appendingPathComponent(name, isDirectory: true)
            )
        }
    }

    private func readMainAccountSyncMarker(at url: URL) -> MainAccountSyncMarker? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(MainAccountSyncMarker.self, from: data)
    }

    private func disableMainAccountSync(paths: InstancePaths) throws {
        let markerURL = paths.codexHome.appendingPathComponent(".codex-manager-sync.json")
        guard fileManager.fileExists(atPath: markerURL.path) else { return }
        guard let marker = readMainAccountSyncMarker(at: markerURL) else {
            throw ProviderStoreError.invalidConfiguration("主账号快照标记无法读取，已保留现有数据。")
        }
        let snapshotHome = paths.codexHome
            .appendingPathComponent(".codex-manager-snapshots", isDirectory: true)
            .appendingPathComponent(marker.snapshotID, isDirectory: true)
        try restoreIsolatedDirectories(snapshotDirectories(paths: paths, snapshotHome: snapshotHome))
        try fileManager.removeItem(at: markerURL)
    }


    private func restoreIsolatedDirectories(_ directories: [SharedDirectory]) throws {
        for directory in directories.reversed() {
            if let destination = symlinkDestination(at: directory.isolatedURL) {
                guard destination.path == directory.snapshotURL.standardizedFileURL.path else {
                    throw ProviderStoreError.invalidConfiguration(
                        "实例的 \(directory.name) 符号链接已被更改，已保留现状。"
                    )
                }
                try fileManager.removeItem(at: directory.isolatedURL)
            } else if fileManager.fileExists(atPath: directory.isolatedURL.path) {
                if fileManager.fileExists(atPath: directory.backupURL.path) {
                    throw ProviderStoreError.invalidConfiguration(
                        "实例的 \(directory.name) 目录已被更改，未覆盖现有文件。"
                    )
                }
                continue
            }

            if fileManager.fileExists(atPath: directory.backupURL.path) {
                try fileManager.moveItem(at: directory.backupURL, to: directory.isolatedURL)
            }
        }
    }

    private func symlinkDestination(at url: URL) -> URL? {
        guard let destination = try? fileManager.destinationOfSymbolicLink(atPath: url.path) else {
            return nil
        }
        if destination.hasPrefix("/") {
            return URL(fileURLWithPath: destination, isDirectory: true).standardizedFileURL
        }
        return url.deletingLastPathComponent()
            .appendingPathComponent(destination, isDirectory: true)
            .standardizedFileURL
    }

    private static func installManagedAPICredentials(
        _ key: String,
        providerID: UUID,
        paths: InstancePaths,
        sqliteHome: URL
    ) throws {
        try Self.validateAPIKey(key)
        guard let executable = bundledCodexCLI() else {
            throw ProviderStoreError.invalidConfiguration("找不到随官方 Codex 安装的 CLI，无法初始化此实例的 API Key 登录。")
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = ["login", "--with-api-key"]
        process.environment = [
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "CODEX_HOME": paths.codexHome.path,
            "CODEX_SQLITE_HOME": sqliteHome.path
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let input = Pipe()
        process.standardInput = input
        do {
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: Data(key.utf8))
            try input.fileHandleForWriting.close()
            process.waitUntilExit()
        } catch {
            process.terminate()
            throw ProviderStoreError.invalidConfiguration("无法安全写入该实例的 API Key 登录缓存。")
        }
        guard process.terminationStatus == 0 else {
            throw ProviderStoreError.invalidConfiguration("官方 Codex CLI 无法保存该 API Key 登录状态，退出代码 \(process.terminationStatus)。")
        }

        let authURL = paths.codexHome.appendingPathComponent("auth.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authURL.path)
        guard let authData = try? Data(contentsOf: authURL), Self.isCodexAPIKeyAuth(data: authData) else {
            throw ProviderStoreError.invalidConfiguration("官方 Codex CLI 未生成预期的 API Key 登录缓存。")
        }
        let markerData = try JSONEncoder().encode(ManagedAuthMarker(providerID: providerID, authData: authData))
        try writePrivate(markerData, to: paths.codexHome.appendingPathComponent(".codex-manager-auth.json"))
    }

    private static func removeManagedAPICredentials(paths: InstancePaths) throws {
        let markerURL = paths.codexHome.appendingPathComponent(".codex-manager-auth.json")
        let authURL = paths.codexHome.appendingPathComponent("auth.json")
        guard let markerData = try? Data(contentsOf: markerURL),
              let marker = try? JSONDecoder().decode(ManagedAuthMarker.self, from: markerData),
              let authData = try? Data(contentsOf: authURL),
              marker.identifiesManager(authData: authData),
              Self.isCodexAPIKeyAuth(data: authData) else {
            return
        }
        try FileManager.default.removeItem(at: authURL)
        try FileManager.default.removeItem(at: markerURL)
    }

    private static func isCodexAPIKeyAuth(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        return isCodexAPIKeyAuth(data: data)
    }

    private static func isCodexAPIKeyAuth(data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let mode = object["auth_mode"] as? String,
              let key = object["OPENAI_API_KEY"] as? String else {
            return false
        }
        return mode == "apikey" && !key.isEmpty && Set(object.keys) == ["auth_mode", "OPENAI_API_KEY"]
    }

    static func importJSON(_ data: Data) throws -> [ProviderImport] {
        let object: Any
        do { object = try JSONSerialization.jsonObject(with: data) }
        catch { throw ProviderStoreError.unsupportedImport(error.localizedDescription) }
        if let bundle = try? JSONDecoder().decode(ProviderBundle.self, from: data), bundle.format == "codex-manager.providers" {
            return bundle.providers.map { ProviderImport(profile: $0, key: nil) }
        }
        let roots: [[String: Any]]
        if let array = object as? [[String: Any]] {
            roots = array
        } else if let root = object as? [String: Any] {
            if let codex = root["codex"] as? [String: Any], let entries = codex["providers"] as? [String: [String: Any]] {
                roots = entries.map { ["id": $0.key].merging($0.value) { current, _ in current } }
            } else if let entries = root["providers"] as? [[String: Any]] {
                roots = entries
            } else if root["settingsConfig"] != nil || root["settings_config"] != nil || root["config"] != nil {
                roots = [root]
            } else {
                throw ProviderStoreError.noImportableProviders
            }
        } else {
            throw ProviderStoreError.noImportableProviders
        }
        return roots.compactMap { jsonProvider($0) }
    }

    static func jsonProvider(_ root: [String: Any]) -> ProviderImport? {
        let rawSettings = root["settingsConfig"] ?? root["settings_config"]
        let settings: [String: Any]
        if let object = rawSettings as? [String: Any] {
            settings = object
        } else if let text = rawSettings as? String,
                  let data = text.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            settings = object
        } else {
            settings = root
        }
        let auth = settings["auth"] ?? root["auth"]
        let config = settings["config"] as? String ?? root["config"] as? String ?? ""
        let parsed = parseTOMLConfig(config)
        if let app = (root["app_type"] ?? root["appType"]) as? String, app != "codex" { return nil }
        if root["category"] as? String == "official" { return nil }
        let provider: [String: Any]
        if let activeID = parsed.activeProvider {
            provider = parsed.providers[activeID] ?? [:]
        } else if parsed.providers.count == 1 {
            provider = parsed.providers.values.first ?? [:]
        } else {
            provider = [:]
        }
        if let wireAPI = provider["wire_api"] as? String, wireAPI != "responses" { return nil }
        let name = (root["name"] as? String) ?? (provider["name"] as? String) ?? "Imported provider"
        let baseURL = (provider["base_url"] as? String) ?? (root["baseURL"] as? String) ?? (root["baseUrl"] as? String) ?? (root["base_url"] as? String) ?? ""
        let model = parsed.model ?? (root["model"] as? String) ?? ""
        let profile = ProviderProfile(
            id: UUID(), name: name, baseURL: baseURL, model: model,
            notes: root["notes"] as? String ?? "", website: root["websiteUrl"] as? String ?? root["website"] as? String ?? "",
            models: catalogModels(from: settings["modelCatalog"] ?? root["modelCatalog"] ?? root["models"]),
            agentModel: parsed.agentValues["default_subagent_model"] as? String ?? "",
            agentReasoning: parsed.agentValues["default_subagent_reasoning_effort"] as? String ?? "",
            agentThreads: (parsed.agentValues["max_concurrent_threads_per_session"] ?? parsed.agentValues["max_threads"]) as? Int
        )
        guard (try? validate(profile: profile)) != nil else { return nil }
        let key = apiKey(from: auth) ?? apiKey(from: root) ?? provider["experimental_bearer_token"] as? String
        return ProviderImport(profile: profile, key: key)
    }

    static func catalogModels(from value: Any?) -> [String] {
        if let models = value as? [String] { return models }
        guard let catalog = value as? [String: Any], let rows = catalog["models"] as? [[String: Any]] else { return [] }
        return rows.compactMap { ($0["model"] ?? $0["id"] ?? $0["slug"]) as? String }
    }

    static func apiKey(from value: Any?) -> String? {
        guard let value else { return nil }
        if let string = value as? String { return string }
        if let object = value as? [String: Any] {
            if let key = object["OPENAI_API_KEY"] as? String, !key.isEmpty { return key }
            if let key = object["apiKey"] as? String, !key.isEmpty { return key }
            if let key = object["api_key"] as? String, !key.isEmpty { return key }
        }
        return nil
    }

    struct ParsedConfig {
        var model: String?
        var activeProvider: String?
        var agentValues: [String: Any] = [:]
        var providers: [String: [String: Any]] = [:]
    }

    static func parseTOMLConfig(_ text: String) -> ParsedConfig {
        var result = ParsedConfig()
        var section = ""
        for rawLine in text.split(separator: "\n") {
            let line = String(rawLine).split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if line.hasPrefix("[") && line.hasSuffix("]") {
                section = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                if section.hasPrefix("model_providers.") {
                    let id = String(section.dropFirst("model_providers.".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    result.providers[id, default: [:]] = result.providers[id, default: [:]]
                }
                continue
            }
            let pair = line.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { continue }
            let key = pair[0].trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            let value = parseTOMLScalar(pair[1])
            if section.isEmpty && key == "model", let value = value as? String { result.model = value }
            else if section.isEmpty && key == "model_provider", let value = value as? String { result.activeProvider = value }
            else if section == "agents", let value { result.agentValues[key] = value }
            else if section.hasPrefix("model_providers."), let value {
                let id = String(section.dropFirst("model_providers.".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                result.providers[id, default: [:]][key] = value
            }
        }
        return result
    }

    static func parseTOMLScalar(_ input: String) -> Any? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = value.first, let last = value.last else { return nil }
        if (first == "\"" && last == "\"") || (first == "'" && last == "'") {
            return String(value.dropFirst().dropLast()).replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
        }
        if let int = Int(value) { return int }
        if value == "true" { return true }
        if value == "false" { return false }
        return nil
    }

    static func importCodexConfig(_ parsed: ParsedConfig) throws -> [ProviderImport] {
        var result: [ProviderImport] = []
        for (id, values) in parsed.providers {
            guard let baseURL = values["base_url"] as? String else { continue }
            if let wireAPI = values["wire_api"] as? String, wireAPI != "responses" { continue }
            let profile = ProviderProfile(
                name: values["name"] as? String ?? id,
                baseURL: baseURL,
                model: parsed.model ?? "",
                agentModel: parsed.agentValues["default_subagent_model"] as? String ?? "",
                agentReasoning: parsed.agentValues["default_subagent_reasoning_effort"] as? String ?? "",
                agentThreads: (parsed.agentValues["max_concurrent_threads_per_session"] ?? parsed.agentValues["max_threads"]) as? Int
            )
            let key = values["experimental_bearer_token"] as? String
            guard (try? validate(profile: profile)) != nil else { continue }
            result.append(ProviderImport(profile: profile, key: key, sourceProviderID: id))
        }
        return result
    }

    static func importCCSwitchSQL(_ sql: String) throws -> [ProviderImport] {
        guard sql.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("-- CC Switch SQLite 导出") else {
            throw ProviderStoreError.unsupportedImport("SQL 文件缺少 CC Switch 导出标记。")
        }
        var result: [ProviderImport] = []
        for statement in splitSQLStatements(sql) {
            for parsed in parseProviderInsert(statement) {
                guard parsed["app_type"] as? String == "codex",
                      let settingsText = parsed["settings_config"] as? String,
                      let data = settingsText.data(using: .utf8),
                      let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let item = jsonProvider(["name": parsed["name"] as? String ?? "Imported provider", "settingsConfig": settings,
                                               "category": parsed["category"] as? String ?? "",
                                               "notes": parsed["notes"] as? String ?? "", "websiteUrl": parsed["website_url"] as? String ?? ""]) else { continue }
                guard (try? validate(profile: item.profile)) != nil else { continue }
                result.append(item)
            }
        }
        return result
    }

    static func splitSQLStatements(_ input: String) -> [String] {
        var statements: [String] = []
        var current = ""
        var quoted = false
        var index = input.startIndex
        while index < input.endIndex {
            let character = input[index]
            if character == "'" {
                let next = input.index(after: index)
                if quoted && next < input.endIndex && input[next] == "'" {
                    current.append("''")
                    index = input.index(after: next)
                    continue
                }
                quoted.toggle()
            }
            if character == ";" && !quoted {
                statements.append(current)
                current = ""
            } else {
                current.append(character)
            }
            index = input.index(after: index)
        }
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { statements.append(current) }
        return statements
    }

    static func parseProviderInsert(_ statement: String) -> [[String: Any]] {
        let pattern = #"(?is)^\s*INSERT\s+INTO\s+["`]?providers["`]?\s*\((.*?)\)\s*VALUES\s*(.*)\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: statement, range: NSRange(statement.startIndex..., in: statement)),
              let columnsRange = Range(match.range(at: 1), in: statement),
              let valuesRange = Range(match.range(at: 2), in: statement) else { return [] }
        let columns = statement[columnsRange].split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "\"`")) }
        let rows = sqlTupleContents(String(statement[valuesRange]))
        return rows.compactMap { row in
            let values = splitSQLValues(row)
            guard columns.count == values.count else { return nil }
            return Dictionary(uniqueKeysWithValues: zip(columns, values).map { ($0.0, $0.1) })
        }
    }

    static func sqlTupleContents(_ input: String) -> [String] {
        var rows: [String] = []
        var current = ""
        var depth = 0
        var quoted = false
        var index = input.startIndex
        while index < input.endIndex {
            let character = input[index]
            if character == "'" {
                let next = input.index(after: index)
                if quoted && next < input.endIndex && input[next] == "'" {
                    if depth > 0 { current.append("''") }
                    index = input.index(after: next)
                    continue
                }
                quoted.toggle()
                if depth > 0 { current.append(character) }
            } else if !quoted && character == "(" {
                depth += 1
                if depth > 1 { current.append(character) }
            } else if !quoted && character == ")" {
                depth -= 1
                if depth == 0 { rows.append(current); current = "" }
                else if depth > 0 { current.append(character) }
            } else if depth > 0 {
                current.append(character)
            }
            index = input.index(after: index)
        }
        return rows
    }

    static func splitSQLValues(_ input: String) -> [Any] {
        var values: [Any] = []
        var current = ""
        var quoted = false
        var index = input.startIndex
        while index < input.endIndex {
            let character = input[index]
            if character == "'" {
                let next = input.index(after: index)
                if quoted && next < input.endIndex && input[next] == "'" {
                    current.append("'")
                    index = input.index(after: next)
                    continue
                }
                quoted.toggle()
                current.append(character)
            } else if character == "," && !quoted {
                values.append(sqlValue(current))
                current = ""
            } else {
                current.append(character)
            }
            index = input.index(after: index)
        }
        values.append(sqlValue(current))
        return values
    }

    static func sqlValue(_ input: String) -> Any {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.uppercased() == "NULL" { return NSNull() }
        if value.first == "'", value.last == "'" {
            return String(value.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        if let number = Int64(value) { return number }
        return value
    }
}
