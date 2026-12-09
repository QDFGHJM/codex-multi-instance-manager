import AppKit
import Darwin
import Foundation

struct LaunchReceipt {
    let processIdentifier: pid_t
    let applicationURL: URL
}

enum CodexLaunchError: LocalizedError {
    case applicationNotInstalled
    case launchFailed
    case launchTimedOut
    case stopFailed

    var errorDescription: String? {
        switch self {
        case .applicationNotInstalled:
            return "没有找到可运行的官方 Codex 应用。请先安装或更新官方应用。"
        case .launchFailed:
            return "官方 Codex 启动进程已退出。请检查官方应用后重试。"
        case .launchTimedOut:
            return "启动请求已发送，但暂未确认独立实例。请稍候查看状态后再重试，避免重复启动。"
        case .stopFailed:
            return "macOS 未能退出此 Codex 实例。"
        }
    }
}

@MainActor
struct CodexLauncher {
    private static let bundleIdentifier = "com.openai.codex"
    private static var pendingLaunches: [UUID: Task<LaunchReceipt, Error>] = [:]

    static func officialApp() -> URL? {
        let installedLocations = [
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier),
            URL(fileURLWithPath: "/Applications/Codex.app", isDirectory: true),
            URL(fileURLWithPath: "/Applications/ChatGPT.app", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications/Codex.app", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Applications/ChatGPT.app", isDirectory: true)
        ]
        return installedLocations.compactMap { $0 }.first {
            guard let bundle = Bundle(url: $0), bundle.bundleIdentifier == bundleIdentifier,
                  let executable = bundle.executableURL else { return false }
            return FileManager.default.isExecutableFile(atPath: executable.path)
        }
    }

    static func officialDarkIcon() -> URL? {
        guard let app = officialApp() else { return nil }
        return ["icon-codex-dark-color.png", "icon-codex-dark-color-beta.png"]
            .map { app.appendingPathComponent("Contents/Resources/\($0)") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func launch(
        instance: CodexInstance,
        dataDirectory: URL,
        environment: [String: String],
        workspaceURL: URL? = nil
    ) async throws -> LaunchReceipt {
        if let pending = pendingLaunches[instance.id] {
            return try await pending.value
        }
        let task = Task {
            try await launch(
                root: dataDirectory.standardizedFileURL,
                environment: environment,
                workspaceURL: workspaceURL?.standardizedFileURL
            )
        }
        pendingLaunches[instance.id] = task
        defer { pendingLaunches[instance.id] = nil }
        return try await task.value
    }

    private static func launch(
        root: URL,
        environment: [String: String],
        workspaceURL: URL?
    ) async throws -> LaunchReceipt {
        guard let app = officialApp() else { throw CodexLaunchError.applicationNotInstalled }
        let home = path(environment["CODEX_HOME"], default: root.appendingPathComponent("codex", isDirectory: true))
        let userData = path(
            environment["CODEX_ELECTRON_USER_DATA_PATH"],
            default: root.appendingPathComponent("app-data", isDirectory: true)
        )
        let sqliteHome = path(
            environment["CODEX_SQLITE_HOME"],
            default: home.appendingPathComponent("sqlite", isDirectory: true)
        )

        if let running = runningApplication(userData: userData) {
            running.activate(options: [])
            return LaunchReceipt(processIdentifier: running.processIdentifier, applicationURL: app)
        }

        try createPrivateDirectory(home)
        try createPrivateDirectory(userData)
        try createPrivateDirectory(sqliteHome)

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = [profileArgument(userData: userData), "-AppleInterfaceStyle", "Dark"]
        configuration.environment = environment.merging([
            "CODEX_HOME": home.path,
            "CODEX_ELECTRON_USER_DATA_PATH": userData.path,
            "CODEX_SQLITE_HOME": sqliteHome.path
        ], uniquingKeysWith: { _, managedValue in managedValue })

        let started: NSRunningApplication
        if let workspaceURL {
            started = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<NSRunningApplication, Error>) in
                NSWorkspace.shared.open([workspaceURL], withApplicationAt: app, configuration: configuration) { application, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let application {
                        continuation.resume(returning: application)
                    } else {
                        continuation.resume(throwing: CodexLaunchError.launchFailed)
                    }
                }
            }
        } else {
            started = try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
        }
        for _ in 0..<120 {
            if let running = runningApplication(userData: userData), running.isFinishedLaunching {
                return LaunchReceipt(processIdentifier: running.processIdentifier, applicationURL: app)
            }
            if started.isTerminated { break }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw started.isTerminated ? CodexLaunchError.launchFailed : CodexLaunchError.launchTimedOut
    }

    static func runningPID(instance: CodexInstance, rootURL: URL) -> pid_t? {
        let userData = rootURL.standardizedFileURL.appendingPathComponent("app-data", isDirectory: true)
        return runningApplication(userData: userData)?.processIdentifier
    }

    static func isRunning(instance: CodexInstance, rootURL: URL) -> Bool {
        runningPID(instance: instance, rootURL: rootURL) != nil
    }

    static func stop(instance: CodexInstance, dataDirectory: URL) throws {
        let userData = dataDirectory.standardizedFileURL.appendingPathComponent("app-data", isDirectory: true)
        guard let running = runningApplication(userData: userData) else { return }
        guard running.terminate() || running.isTerminated else { throw CodexLaunchError.stopFailed }
    }

    private static func profileArgument(userData: URL) -> String {
        "--user-data-dir=\(userData.standardizedFileURL.path)"
    }

    private static func runningApplication(userData: URL) -> NSRunningApplication? {
        let expectedArgument = profileArgument(userData: userData)
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).first { app in
            !app.isTerminated && processHasArgument(app.processIdentifier, expectedArgument)
        }
    }

    // Match a complete argument so one profile path cannot match a longer profile name.
    private static func processHasArgument(_ pid: pid_t, _ expectedArgument: String) -> Bool {
        var query: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&query, UInt32(query.count), nil, &size, nil, 0) == 0,
              size > MemoryLayout<Int32>.size else { return false }

        var bytes = [UInt8](repeating: 0, count: size)
        let status = bytes.withUnsafeMutableBytes { buffer in
            sysctl(&query, UInt32(query.count), buffer.baseAddress, &size, nil, 0)
        }
        guard status == 0, size > MemoryLayout<Int32>.size else { return false }

        let argumentCount = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        let payload = bytes[MemoryLayout<Int32>.size..<size]
        guard argumentCount > 0, let executableEnd = payload.firstIndex(of: 0) else { return false }

        var start = payload.index(after: executableEnd)
        while start < payload.endIndex, payload[start] == 0 { start += 1 }
        let expected = Array(expectedArgument.utf8)
        for _ in 0..<argumentCount where start < payload.endIndex {
            guard let end = payload[start...].firstIndex(of: 0) else { break }
            if payload[start..<end].elementsEqual(expected) { return true }
            start = payload.index(after: end)
        }
        return false
    }

    private static func createPrivateDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    private static func path(_ candidate: String?, default defaultURL: URL) -> URL {
        guard let candidate, !candidate.isEmpty else { return defaultURL.standardizedFileURL }
        return URL(fileURLWithPath: candidate, isDirectory: true).standardizedFileURL
    }
}
