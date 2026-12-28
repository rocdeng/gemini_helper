import Foundation

enum AgentIntegrationTarget: String, CaseIterable {
    case claude
    case kiro
    case codex
    case antigravity

    var title: String {
        switch self {
        case .claude: return "Claude Code"
        case .kiro: return "Kiro CLI"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity（反重力）"
        }
    }

    var executableName: String {
        switch self {
        case .claude: return "claude"
        case .kiro: return "kiro-cli"
        case .codex: return "codex"
        case .antigravity: return "antigravity"
        }
    }
}

enum AgentIntegrationError: LocalizedError {
    case executableNotFound(String)
    case skillResourceMissing
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .executableNotFound(let name): return "未找到 \(name) 命令"
        case .skillResourceMissing: return "App 内缺少 gemini-app Skill 资源"
        case .commandFailed(let message): return message
        }
    }
}

enum AgentIntegration {
    static let serverName = "gemini-app"

    static func install(target: AgentIntegrationTarget, endpoint: String) throws -> String {
        let skill = try skillContent()
        do {
            switch target {
            case .claude:
                try installSkill(skill, to: home(".claude/skills/\(serverName)/SKILL.md"))
                try backupIfExists(home(".claude.json"))
                let claude = try findExecutable(target.executableName)
                _ = try? run(claude, ["mcp", "remove", serverName])
                _ = try run(claude, ["mcp", "add", "--transport", "http", "-s", "user", serverName, endpoint])
                return "已接入 Claude Code，并安装 Skill。请重启 Claude Code 或新开会话。"
            case .kiro:
                try installSkill(skill, to: home(".kiro/skills/\(serverName)/SKILL.md"))
                try backupIfExists(home(".kiro/settings/mcp.json"))
                let kiro = try findExecutable(target.executableName)
                _ = try run(kiro, ["mcp", "add", "--name", serverName, "--url", endpoint, "--scope", "global", "--force"])
                return "已接入 Kiro CLI，并安装 Skill。请重启 Kiro 或新开会话。"
            case .codex:
                try installSkill(skill, to: home(".codex/skills/\(serverName)/SKILL.md"))
                try backupIfExists(home(".codex/config.toml"))
                let codex = try findExecutable(target.executableName)
                _ = try? run(codex, ["mcp", "remove", serverName])
                _ = try run(codex, ["mcp", "add", serverName, "--url", endpoint])
                return "已接入 Codex，并安装 Skill。请重启 Codex 或新开会话。"
            case .antigravity:
                try installSkill(skill, to: home(".gemini/config/skills/\(serverName)/SKILL.md"))
                let configURL = home(".gemini/config/mcp_config.json")
                try backupIfExists(configURL)
                var root: [String: Any] = [:]
                if FileManager.default.fileExists(atPath: configURL.path) {
                    let data = try Data(contentsOf: configURL)
                    guard let parsed = try? JSONSerialization.jsonObject(with: data),
                          let object = parsed as? [String: Any] else {
                        throw AgentIntegrationError.commandFailed("mcp_config.json 不是有效的 JSON 对象，未修改")
                    }
                    root = object
                }
                var servers = root["mcpServers"] as? [String: Any] ?? [:]
                servers[serverName] = ["url": endpoint]
                root["mcpServers"] = servers
                try FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let output = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
                try output.write(to: configURL, options: .atomic)
                return "已接入 Antigravity（反重力），并安装 Skill。请重启 Antigravity 或新开会话。"
            }
        } catch let error as AgentIntegrationError {
            switch error {
            case .executableNotFound:
                throw error
            case .skillResourceMissing:
                throw error
            case .commandFailed:
                throw AgentIntegrationError.commandFailed("Skill 已写入，但 MCP 注册失败：\(error.localizedDescription)")
            }
        }
    }

    static func isInstalled(_ target: AgentIntegrationTarget) -> Bool {
        if target == .antigravity {
            let candidates = [
                "/Applications/Antigravity.app",
                home("Applications/Antigravity.app").path,
                home(".gemini/config").path,
                home(".gemini/antigravity").path,
            ]
            return candidates.contains { FileManager.default.fileExists(atPath: $0) }
        }
        return (try? findExecutable(target.executableName)) != nil
    }

    static func skillContent() throws -> String {
        if let url = Bundle.main.url(forResource: "SKILL", withExtension: "md", subdirectory: "skills/\(serverName)"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            return text
        }
        throw AgentIntegrationError.skillResourceMissing
    }

    private static func installSkill(_ content: String, to url: URL) throws {
        try backupIfExists(url)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func backupIfExists(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let backup = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).bak-\(formatter.string(from: Date()))")
        try? FileManager.default.removeItem(at: backup)
        try FileManager.default.copyItem(at: url, to: backup)
    }

    private static func home(_ relative: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(relative)
    }

    private static func findExecutable(_ name: String) throws -> String {
        let paths = [
            home(".local/bin/\(name)").path,
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)",
        ]
        if let found = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            return found
        }
        throw AgentIntegrationError.executableNotFound(name)
    }

    private static func run(_ executable: String, _ args: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(home(".local/bin").path):/usr/bin:/bin:/usr/sbin:/sbin"
        process.environment = env
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        process.waitUntilExit()
        let stdout = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let stderr = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            let detail = stderr.isEmpty ? stdout : stderr
            throw AgentIntegrationError.commandFailed(
                "\(URL(fileURLWithPath: executable).lastPathComponent) 执行失败：\(detail.trimmingCharacters(in: .whitespacesAndNewlines))"
            )
        }
        return stdout
    }
}
