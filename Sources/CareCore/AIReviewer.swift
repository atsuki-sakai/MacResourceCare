import Darwin
import Foundation

public enum AIProvider: String, CaseIterable, Codable, Sendable {
    case claude, codex
}

struct ReviewError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// The only output understood by the cleanup engine is a subset of its own candidate IDs.
public struct AIReviewer: Sendable {
    private let executableOverride: URL?
    private let timeout: TimeInterval

    public init() {
        executableOverride = nil
        timeout = 90
    }

    init(executable: URL, timeout: TimeInterval = 90) {
        executableOverride = executable
        self.timeout = timeout
    }

    public func approve(_ candidates: [CleanupCandidate], provider: AIProvider) async throws -> Set<String> {
        guard !candidates.isEmpty else { return [] }
        let request = try ReviewRequest(candidates.map { (id: $0.id, category: $0.kind.rawValue, bytes: $0.bytes) })
        return try await review(request, provider: provider)
    }

    func review(_ request: ReviewRequest, provider: AIProvider) async throws -> Set<String> {
        let fm = FileManager.default
        let executable = try executableOverride ?? Self.executable(for: provider)
        let directory = fm.temporaryDirectory.appendingPathComponent("MacResourceCare-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: directory) }
        let runner = ReviewCLI(executable: executable, directory: directory, timeout: timeout)
        let response: Data
        switch provider {
        case .claude:
            let safe = ["--safe-mode", "--restricted", "--strict-mcp-config", "--setting-sources", "", "--settings", #"{"disableAllHooks":true,"disableClaudeAiConnectors":true}"#]
            let status = try await runner.run(safe + ["auth", "status", "--json"], isLoginCheck: true)
            guard let auth = try? JSONSerialization.jsonObject(with: status) as? [String: Any],
                  auth["loggedIn"] as? Bool == true, auth["authMethod"] as? String == "claude.ai",
                  auth["apiProvider"] as? String == "firstParty" else { throw Self.loginError(provider) }
            let output = try await runner.run(safe + ["-p", "--tools", "", "--disable-slash-commands", "--no-chrome",
                "--permission-mode", "dontAsk", "--no-session-persistence", "--system-prompt", ReviewRequest.instruction,
                "--output-format", "json"], input: request.prompt)
            guard let object = try? JSONSerialization.jsonObject(with: output) as? [String: Any],
                  object["type"] as? String == "result", object["subtype"] as? String == "success",
                  object["is_error"] as? Bool == false, let result = object["result"] as? String else {
                throw ReviewRequest.invalidReply
            }
            response = Data(result.utf8)
        case .codex:
            let status = try await runner.run(["login", "status"], isLoginCheck: true, mergeErrors: true)
            let loggedIn = String(decoding: status, as: UTF8.self).split(whereSeparator: \.isNewline)
                .contains { $0.trimmingCharacters(in: .whitespaces) == "Logged in using ChatGPT" }
            guard loggedIn else { throw Self.loginError(provider) }
            let schema = directory.appendingPathComponent("schema.json")
            try Data(ReviewRequest.schema.utf8).write(to: schema)
            let instructions = directory.appendingPathComponent("instructions.txt")
            try Data(ReviewRequest.instruction.utf8).write(to: instructions)
            let resultFile = directory.appendingPathComponent("answer.json")
            try await runner.run(Self.codexArguments(schema: schema, output: resultFile, instructions: instructions), input: request.prompt, discardOutput: true, hideCodexInstructions: true)
            response = try ReviewCLI.limitedData(resultFile)
        }
        return try request.parse(response)
    }

    private static func codexArguments(schema: URL, output: URL, instructions: URL) -> [String] {
        var args = ["exec", "--ignore-user-config", "--ignore-rules", "--skip-git-repo-check", "--ephemeral", "--strict-config"]
        let config = ["model_provider=\"openai\"", "forced_login_method=\"chatgpt\"", "approval_policy=\"never\"",
                      "default_permissions=\"mac-resource-care\"", "permissions.mac-resource-care.filesystem={\":root\"=\"deny\"}",
                      "permissions.mac-resource-care.network.enabled=false", "web_search=\"disabled\"", "mcp_servers={}",
                      "model_instructions_file=\(instructions.path)", "tools.experimental_request_user_input.enabled=false",
                      "include_collaboration_mode_instructions=false", "project_doc_max_bytes=0", "include_environment_context=false", "skills.include_instructions=false",
                      "include_apps_instructions=false", "include_permissions_instructions=false", "skills.max_context_tokens=1"]
        for setting in config { args += ["-c", setting] }
        for feature in ["shell_tool", "unified_exec", "shell_snapshot", "apps", "hooks", "plugins", "computer_use", "view_image",
                        "image_generation", "multi_agent", "multi_agent_v2", "code_mode", "code_mode_host", "skill_search", "memories", "goals"] {
            args += ["--disable", feature]
        }
        args += ["--enable", "skip_host_skill_discovery", "--output-schema", schema.path, "--output-last-message", output.path, "-"]
        return args
    }

    private static func loginError(_ provider: AIProvider) -> ReviewError {
        ReviewError(provider == .claude ? "Claude CodeでClaudeのサブスクリプションにログインしてください。" : "Codex CLIでChatGPTにログインしてください。")
    }

    private static func executable(for provider: AIProvider) throws -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let directories = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/Applications/Codex.app/Contents/Resources"]
        for directory in directories {
            let url = URL(fileURLWithPath: directory).appendingPathComponent(provider.rawValue)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        throw ReviewError("\(provider.rawValue) CLIが見つかりません。~/.local/bin、/opt/homebrew/bin、/usr/local/bin のいずれかにインストールしてください。")
    }
}

struct ReviewRequest {
    static let instruction = """
    You review storage-cleanup candidates pre-screened by a deterministic macOS application. Only approve entries whose supplied category is recoverable. packageCache represents a redownloadable package archive; compilerCache represents regenerable compiler data; dockerBuildCache is unused Docker build cache; dockerImage is an unreferenced official Docker Hub image with a verified downloadable digest; databaseBackup is an exact duplicate of a static backup with a retained copy; gitWorktree and mergedWorktree are pre-screened, inactive linked working trees with every change committed and either integrated into the primary branch or pushed with a GitHub pull request, whose ignored configuration files are backed up before removal; aiTemporaryFiles are temporary files of Claude Code or Codex sessions that have ended and that no process uses; projectBuildCache is a pre-screened regenerable build artifact in a verified repository. rustBuildCache contains regenerable Cargo build outputs verified in a verified checkout. Defer when uncertain. Return only a JSON object with one property, approved, an array of the approved candidate tokens. An empty array is valid. Never request tools or propose commands.
    """
    static let schema = #"{"type":"object","properties":{"approved":{"type":"array","items":{"type":"string"}}},"required":["approved"],"additionalProperties":false}"#
    static let invalidReply = ReviewError("AIの回答を検証できなかったため、掃除を中止しました。")
    let prompt: Data
    let ids: [String: String]

    init(_ items: [(id: String, category: String, bytes: Int64?)]) throws {
        guard items.count <= 12, Set(items.map(\.id)).count == items.count else { throw Self.invalidReply }
        var tokens: [String: String] = [:]
        var payload: [[String: String]] = []
        for (index, item) in items.enumerated() {
            guard CleanupKind(rawValue: item.category) != nil else { throw Self.invalidReply }
            let token = "c\(index + 1)"
            tokens[token] = item.id
            let size = item.bytes.map { $0 / (1024 * 1024) }
            payload.append(["token": token, "category": item.category, "sizeMiB": size.map(String.init) ?? "unknown"])
        }
        ids = tokens
        var data = Data((Self.instruction + "\nCandidates:\n").utf8)
        data.append(try JSONSerialization.data(withJSONObject: payload, options: .sortedKeys))
        prompt = data
    }

    func parse(_ data: Data) throws -> Set<String> {
        // This intentionally narrow grammar also rejects duplicate JSON keys, which Foundation normally coalesces.
        let text = String(decoding: data, as: UTF8.self)
        let pattern = #"\A\s*\{\s*"approved"\s*:\s*\[\s*(?:"c[0-9]+"\s*(?:,\s*"c[0-9]+"\s*)*)?\]\s*\}\s*\z"#
        guard data.count <= 4096, text.range(of: pattern, options: .regularExpression) != nil,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let tokens = object["approved"] as? [String],
              Set(tokens).count == tokens.count, tokens.allSatisfy({ ids[$0] != nil }) else { throw Self.invalidReply }
        return Set(tokens.compactMap { ids[$0] })
    }
}

/// The subprocess receives an allowlisted environment. No shell is involved. Output and time are bounded.
private struct ReviewCLI {
    let executable: URL
    let directory: URL
    let timeout: TimeInterval
    static let maxBytes = 131_072

    static func limitedData(_ file: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        guard data.count <= maxBytes else { throw ReviewRequest.invalidReply }
        return data
    }

    @discardableResult
    func run(_ arguments: [String], input: Data = Data(), isLoginCheck: Bool = false,
             mergeErrors: Bool = false, discardOutput: Bool = false, hideCodexInstructions: Bool = false) async throws -> Data {
        try Task.checkCancellation()
        let inputURL = directory.appendingPathComponent("input")
        let outputURL = directory.appendingPathComponent("stdout")
        try input.write(to: inputURL)
        try Data().write(to: outputURL)
        let inputFile = try FileHandle(forReadingFrom: inputURL)
        let outputFile = try FileHandle(forWritingTo: outputURL)
        defer { try? inputFile.close(); try? outputFile.close() }
        let process = Process()
        if hideCodexInstructions {
            // Codex loads its global AGENTS.md even with --ignore-user-config and project_doc_max_bytes=0.
            let profile = #"""
            (version 1)
            (allow default)
            (deny file-read* (regex #"/AGENTS(\.override)?\.md$") (with errno 2))
            """#
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            process.arguments = ["-p", profile, executable.path] + arguments
        } else {
            process.executableURL = executable
            process.arguments = arguments
        }
        process.currentDirectoryURL = directory
        process.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path, "LANG": "en_US.UTF-8",
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "DISABLE_AUTOUPDATER": "1", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"]
        process.standardInput = inputFile
        process.standardOutput = discardOutput ? FileHandle.nullDevice : outputFile
        process.standardError = mergeErrors ? outputFile : FileHandle.nullDevice
        try process.run()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(Int((isLoginCheck ? min(timeout, 15) : timeout) * 1000)))
        defer {
            if process.isRunning {
                let pid = process.processIdentifier
                // A dedicated process group also includes any CLI helper children.
                kill(getpgid(pid) == pid ? -pid : pid, SIGKILL)
                process.waitUntilExit()
            }
        }
        while process.isRunning {
            try Task.checkCancellation()
            guard clock.now < deadline else { throw ReviewError("AIの応答が時間内に完了しなかったため、掃除を中止しました。") }
            guard try outputFile.offset() <= Self.maxBytes else { throw ReviewRequest.invalidReply }
            try await Task.sleep(nanoseconds: 80_000_000)
        }
        guard process.terminationStatus == 0 else {
            if isLoginCheck { throw ReviewError("\(executable.lastPathComponent) のログインを確認できません。CLIを確認してください。") }
            throw ReviewError("\(executable.lastPathComponent) の審査に失敗しました。CLIのバージョン、ログイン、利用上限を確認してください。")
        }
        return try Self.limitedData(outputURL)
    }
}
