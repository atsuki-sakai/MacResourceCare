import Darwin
import Foundation

public struct CodexHookIntegration {
    private let helpers: URL
    private let home: URL
    private var file: URL { home.appendingPathComponent("hooks.json") }
    private static let events = ["UserPromptSubmit", "Stop", "Interrupt", "SessionEnd", "PreToolUse"]

    public init(helpers: URL, codexHome: URL? = nil) {
        self.helpers = helpers
        let configured = ProcessInfo.processInfo.environment["CODEX_HOME"]
        home = codexHome ?? configured.flatMap {
            $0.hasPrefix("/") ? URL(fileURLWithPath: $0, isDirectory: true) : nil
        } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
    }

    private var hookCommand: String {
        let path = helpers.appendingPathComponent("care-codex-hook").path
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private func original() throws -> Data? {
        var info = stat()
        guard lstat(file.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_nlink == 1, info.st_size < 8_388_608 else {
            throw Failure(message: "Codexのhooks.jsonが通常のユーザー設定ファイルか確認してください。")
        }
        return try Data(contentsOf: file)
    }

    private func parse(_ data: Data?) throws -> [String: Any] {
        guard let data else { return [:] }
        guard let document = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              document["hooks"] == nil || document["hooks"] is [String: Any] else {
            throw Failure(message: "既存のCodexフック設定を読み取れません。")
        }
        return document
    }

    private func handlers(for event: String, in events: [String: Any]) throws -> [[String: Any]] {
        guard let value = events[event] else { return [] }
        guard let groups = value as? [[String: Any]], groups.allSatisfy({ $0["hooks"] is [[String: Any]] }) else {
            throw Failure(message: "Codexの\(event)のフック設定形式を確認してください。")
        }
        return groups
    }

    private func ours(_ handler: [String: Any]) -> Bool {
        handler["type"] as? String == "command" && handler["command"] as? String == hookCommand
    }

    public func isInstalled() throws -> Bool {
        let events = try parse(original())["hooks"] as? [String: Any] ?? [:]
        return try Self.events.allSatisfy { event in
            try handlers(for: event, in: events).contains { group in
                (group["hooks"] as? [[String: Any]])?.contains(where: ours) == true
            }
        }
    }

    public func setEnabled(_ enabled: Bool) throws {
        try update(enabled)
        if !enabled { try JobGate().finishAllTurns() }
    }

    // A separate lock serializes this app's toggles. Recheck the original
    // contents before replacing them so edits from another editor are detected.
    func update(_ enabled: Bool) throws {
        let fm = FileManager.default
        if enabled {
            guard fm.isExecutableFile(atPath: helpers.appendingPathComponent("care-codex-hook").path) else {
                throw Failure(message: "アプリのCodex連携ヘルパーが見つかりません。")
            }
            try fm.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } else if !fm.fileExists(atPath: home.path) { return }
        let lock = Darwin.open(home.appendingPathComponent(".mac-resource-care.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw Failure(message: "別の操作がフック設定を更新中です。") }
        let before = try original()
        var document = try parse(before)
        var events = document["hooks"] as? [String: Any] ?? [:]
        for event in Self.events {
            var groups = try handlers(for: event, in: events)
            if enabled {
                if groups.contains(where: { group in (group["hooks"] as? [[String: Any]])?.contains(where: ours) == true }) { continue }
                let handler: [String: Any] = [
                    "type": "command", "command": hookCommand,
                    "timeout": event == "UserPromptSubmit" ? 600 : 3,
                    "statusMessage": event == "UserPromptSubmit" ? "Mac Resource Care · 実行枠を確認中" : "Mac Resource Care"
                ]
                var group: [String: Any] = ["hooks": [handler]]
                if event == "PreToolUse" { group["matcher"] = "Bash" }
                groups.append(group)
            } else {
                groups = groups.compactMap { group in
                    let previous = group["hooks"] as? [[String: Any]] ?? []
                    guard previous.contains(where: ours) else { return group }
                    let others = previous.filter { !ours($0) }
                    guard !others.isEmpty else { return nil }
                    var kept = group
                    kept["hooks"] = others
                    return kept
                }
            }
            if groups.isEmpty { events.removeValue(forKey: event) } else { events[event] = groups }
        }
        document["hooks"] = events
        let after = try JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        if let before, try NSDictionary(dictionary: parse(before)).isEqual(to: document) { return }
        if before == nil && !enabled { return }
        let temporary = home.appendingPathComponent(".mac-resource-care-\(UUID().uuidString).tmp")
        let fd = Darwin.open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { unlink(temporary.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: after)
        try handle.synchronize()
        try handle.close()
        guard try original() == before else { throw Failure(message: "Codexの設定が更新されました。もう一度お試しください。") }
        guard rename(temporary.path, file.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
