import Darwin
import Foundation

public struct CodexAgentLimitSnapshot: Sendable {
    public let value: Int?
    fileprivate let key: String
    fileprivate let version: String
}

public struct CodexAgentLimit: Sendable {
    private let binary: URL?
    private let home: URL?

    public init() { binary = nil; home = nil }
    init(executable: URL, home: URL) { self.binary = executable; self.home = home }

    public func read() throws -> CodexAgentLimitSnapshot {
        try withServer { try snapshot($0) }
    }

    public func apply(_ value: Int, replacing previous: CodexAgentLimitSnapshot) throws -> CodexAgentLimitSnapshot {
        guard value >= 1 else { throw ConfigError("1以上の整数を指定してください。") }
        return try withServer { server in
            let reply = try server.request("config/value/write", [
                "keyPath": "agents.\(previous.key)", "value": value, "mergeStrategy": "replace",
                "expectedVersion": previous.version
            ])
            guard reply["status"] as? String == "ok" else {
                throw ConfigError("Codexで別の設定が優先されています。現在値を再取得してください。")
            }
            let updated = try snapshot(server)
            guard updated.value == value else { throw ConfigError("保存後の実効値を確認できませんでした。再取得してください。") }
            return updated
        }
    }

    private func snapshot(_ server: ConfigServer) throws -> CodexAgentLimitSnapshot {
        let response = try server.request("config/read", ["includeLayers": true])
        guard let config = response["config"] as? [String: Any], config.keys.contains("agents"),
              let layers = response["layers"] as? [[String: Any]],
              let user = layers.first(where: {
                  guard let name = $0["name"] as? [String: Any] else { return false }
                  return name["type"] as? String == "user" && (name["profile"] == nil || name["profile"] is NSNull)
              }), let version = user["version"] as? String, let raw = user["config"] as? [String: Any] else {
            throw ConfigError("このCodexの設定とバージョン情報を確認できませんでした。")
        }
        let modern = "max_concurrent_threads_per_session", legacy = "max_threads"
        let agents = config["agents"] as? [String: Any]
        guard config["agents"] is NSNull || agents != nil else { throw ConfigError("Codexの設定形式を確認できません。") }
        let current = agents?[modern] ?? agents?[legacy]
        var value: Int?
        if let current, !(current is NSNull) {
            guard let number = current as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let count = Int(number.stringValue), count > 0 else {
                throw ConfigError("Codexのサブエージェント上限を読み取れませんでした。")
            }
            value = count
        }
        let original = raw["agents"] as? [String: Any]
        // config/read normalizes the legacy alias. Update the original spelling to avoid duplicate TOML fields.
        let key = [legacy, modern].first { original?[$0] != nil } ?? (agents?[modern] != nil ? modern : legacy)
        return CodexAgentLimitSnapshot(value: value, key: key, version: version)
    }

    private func withServer<T>(_ action: (ConfigServer) throws -> T) throws -> T {
        let fm = FileManager.default
        let search = ["/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
                      "/Applications/Codex.app/Contents/Resources/codex", "/opt/homebrew/bin/codex",
                      "/usr/local/bin/codex", fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/codex").path]
        guard let executable = binary ?? search.first(where: fm.isExecutableFile(atPath:)).map({ URL(fileURLWithPath: $0) }) else {
            throw ConfigError("Codexの実行ファイルを見つけられませんでした。")
        }
        let server = try ConfigServer(executable, home: home)
        defer { server.close() }
        _ = try server.request("initialize", ["clientInfo": ["name": "mac_resource_care", "title": "Mac Resource Care", "version": "1"],
                                             "capabilities": [:]])
        try server.initialized()
        return try action(server)
    }
}

private struct ConfigError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// A short-lived stdio connection. Only configuration methods are used; no thread or model is started.
private final class ConfigServer {
    private let process = Process(), input = Pipe(), output = Pipe()
    private var buffer = Data(), sequence = 0

    init(_ executable: URL, home: URL?) throws {
        process.executableURL = executable
        process.arguments = ["app-server", "--stdio", "-c", "analytics.enabled=false"]
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        var environment = ["HOME": home?.path ?? FileManager.default.homeDirectoryForCurrentUser.path,
                           "PATH": "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin", "LANG": "C"]
        environment["CODEX_HOME"] = home?.path ?? ProcessInfo.processInfo.environment["CODEX_HOME"]
        process.environment = environment
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
    }

    func close() {
        try? input.fileHandleForWriting.close()
        let end = DispatchTime.now() + .seconds(1)
        while process.isRunning && DispatchTime.now() < end { usleep(10_000) }
        if process.isRunning { process.terminate() }
        try? output.fileHandleForReading.close()
    }

    func initialized() throws {
        try input.fileHandleForWriting.write(contentsOf: Data("{\"method\":\"initialized\",\"params\":{}}\n".utf8))
    }

    func request(_ method: String, _ params: [String: Any]) throws -> [String: Any] {
        sequence += 1
        var data = try JSONSerialization.data(withJSONObject: ["id": sequence, "method": method, "params": params])
        data.append(10)
        try input.fileHandleForWriting.write(contentsOf: data)
        let end = DispatchTime.now() + .seconds(8)
        let fd = output.fileHandleForReading.fileDescriptor
        while DispatchTime.now() < end {
            try Task.checkCancellation()
            if let newline = buffer.firstIndex(of: 10) {
                let next = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                guard let message = try JSONSerialization.jsonObject(with: next) as? [String: Any],
                      message["id"] as? Int == sequence else { continue }
                guard let result = message["result"] as? [String: Any] else {
                    throw ConfigError("Codexの設定が変更されたか、設定APIが要求を受け付けませんでした。現在値を再取得してください。")
                }
                return result
            }
            var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pollFD, 1, 100)
            if ready < 0 && errno == EINTR { continue }
            guard ready >= 0 else { throw ConfigError("Codexとの通信が中断しました。") }
            if ready == 0 { continue }
            var bytes = [UInt8](repeating: 0, count: 32 * 1024)
            let count = Darwin.read(fd, &bytes, bytes.count)
            guard count > 0, buffer.count + count <= 8 * 1024 * 1024 else { throw ConfigError("Codexの設定応答を読み取れませんでした。") }
            buffer.append(contentsOf: bytes.prefix(count))
        }
        throw ConfigError("Codexの設定応答がタイムアウトしました。")
    }
}
