import Darwin
import Foundation

struct AITemporaryEntry: Sendable, Equatable {
    let path: String
    let stamp: Stamp
    let bytes: Int64
}

/// One Claude Code session folder, or every idle Codex temporary item at once.
struct AITemporaryBatch: Sendable {
    let title: String
    let entries: [AITemporaryEntry]
    var bytes: Int64 { entries.reduce(0) { $0 + $1.bytes } }
    var key: String { entries.map { $0.path + "|" + $0.stamp.key }.joined(separator: "\0") }
}

/// What running sessions and processes are using right now.
struct AIActivity: Sendable {
    let openPaths: [String]
    let commands: [String]
    let liveSessionIDs: Set<String>

    func isActive(_ path: String, sessionID: String? = nil) -> Bool {
        if let sessionID, liveSessionIDs.contains(sessionID) || commands.contains(where: { $0.contains(sessionID) }) {
            return true
        }
        let name = (path as NSString).lastPathComponent
        return openPaths.contains { $0 == path || $0.hasPrefix(path + "/") } || commands.contains { $0.contains(name) }
    }
}

/// Temporary files that Claude Code and Codex leave behind after their sessions end.
/// Anything a live session or process still uses is kept.
struct AITemporaryFiles: Sendable {
    let claudeRoot: String
    let codexTemporary: String
    let codexHome: String
    let claudeSessions: String
    /// Items written this recently may belong to a session that has not opened them yet.
    let graceSeconds: Int
    let activity: @Sendable () throws -> AIActivity

    static var standard: Self {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let codex = ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? home + "/.codex"
        let sessions = home + "/.claude/sessions"
        return Self(claudeRoot: realPath("/tmp/claude-\(getuid())") ?? "/private/tmp/claude-\(getuid())",
                    codexTemporary: realPath(NSTemporaryDirectory()) ?? NSTemporaryDirectory(),
                    codexHome: codex + "/.tmp", claudeSessions: sessions, graceSeconds: 600,
                    activity: { try currentActivity(sessions: sessions) })
    }

    func scan(now: Int = Int(Date().timeIntervalSince1970)) throws -> [AITemporaryBatch] {
        let activity = try activity()
        var batches: [AITemporaryBatch] = []
        for project in Self.children(claudeRoot, directories: true, pattern: #"^[A-Za-z0-9._-]+$"#) {
            for session in Self.children(project, directories: true, pattern: Self.uuidPattern) {
                try Task.checkCancellation()
                let id = (session as NSString).lastPathComponent
                guard !activity.isActive(session, sessionID: id), let entry = try idle(session, now: now) else { continue }
                batches.append(AITemporaryBatch(title: "Claude Code の一時ファイル（セッション \(id.prefix(8))）", entries: [entry]))
            }
        }
        var codex: [AITemporaryEntry] = []
        for path in codexPaths() {
            try Task.checkCancellation()
            guard !activity.isActive(path), let entry = try idle(path, now: now) else { continue }
            codex.append(entry)
        }
        if !codex.isEmpty { batches.append(AITemporaryBatch(title: "Codex の一時ファイル \(codex.count)件", entries: codex)) }
        return batches
    }

    func remove(_ batch: AITemporaryBatch, now: Int = Int(Date().timeIntervalSince1970)) throws -> String {
        let activity = try activity()
        var removed = 0
        var bytes: Int64 = 0
        for entry in batch.entries {
            try Task.checkCancellation()
            guard isKnownLocation(entry.path) else { throw CleanupError.changed }
            let id = (entry.path as NSString).lastPathComponent
            guard !activity.isActive(entry.path, sessionID: entry.path.hasPrefix(claudeRoot + "/") ? id : nil),
                  let current = try idle(entry.path, now: now), current.stamp == entry.stamp else { continue }
            try FileManager.default.removeItem(atPath: entry.path)
            removed += 1
            bytes += current.bytes
        }
        guard removed > 0 else { throw CleanupError.changed }
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        let kept = batch.entries.count - removed
        return "終了したセッションの一時ファイル\(removed)件（\(size)）を削除しました" + (kept > 0 ? "。使用中になった\(kept)件は残しました" : "")
    }

    private static let uuidPattern = #"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"#

    private func codexPaths() -> [String] {
        Self.children(codexTemporary, directories: false, pattern: #"^\.com\.openai\.codex\.[A-Za-z0-9]{6}$"#)
            + Self.children(codexTemporary, directories: true, pattern: #"^codex-artifact-session-[A-Za-z0-9]{6}$"#)
            + Self.children(codexHome, directories: true, pattern: #"^git-[A-Za-z0-9]{6}$"#)
    }

    private func isKnownLocation(_ path: String) -> Bool {
        let parent = (path as NSString).deletingLastPathComponent
        if (parent as NSString).deletingLastPathComponent == claudeRoot {
            return Self.matches((path as NSString).lastPathComponent, Self.uuidPattern)
        }
        return codexPaths().contains(path)
    }

    /// The item and its size, when it is owned by this user, holds only ordinary files, and has been quiet long enough.
    private func idle(_ path: String, now: Int) throws -> AITemporaryEntry? {
        var base = stat()
        guard lstat(path, &base) == 0, base.st_uid == getuid() else { return nil }
        var newest = base.st_mtimespec.tv_sec
        var bytes = Int64(base.st_blocks) * 512
        if base.st_mode & S_IFMT == S_IFDIR {
            var failed = false
            guard let iterator = FileManager.default.enumerator(at: URL(fileURLWithPath: path, isDirectory: true),
                      includingPropertiesForKeys: nil, options: [], errorHandler: { _, _ in failed = true; return false })
            else { return nil }
            for case let item as URL in iterator {
                try Task.checkCancellation()
                var info = stat()
                guard lstat(item.path, &info) == 0, info.st_uid == getuid(), info.st_dev == base.st_dev else { return nil }
                newest = max(newest, info.st_mtimespec.tv_sec)
                bytes += Int64(info.st_blocks) * 512
            }
            if failed { return nil }
        } else if base.st_mode & S_IFMT != S_IFREG {
            return nil
        }
        guard newest <= now - graceSeconds else { return nil }
        return AITemporaryEntry(path: path, stamp: Stamp(base), bytes: bytes)
    }

    private static func children(_ folder: String, directories: Bool, pattern: String) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return [] }
        return names.sorted().compactMap { name in
            guard matches(name, pattern) else { return nil }
            let path = folder + "/" + name
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            let kind = info.st_mode & S_IFMT
            return (directories ? kind == S_IFDIR : kind == S_IFREG) ? path : nil
        }
    }

    private static func matches(_ name: String, _ pattern: String) -> Bool {
        name.range(of: pattern, options: .regularExpression) != nil
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = Darwin.realpath(path, nil) else { return nil }
        defer { free(resolved) }
        var value = String(cString: resolved)
        while value.count > 1, value.hasSuffix("/") { value.removeLast() }
        return value
    }

    static func currentActivity(sessions: String) throws -> AIActivity {
        let own = getpid()
        let listed = try CommandOutput.run("/bin/ps", ["-axo", "pid=,command="])
        guard listed.code == 0 else { throw CleanupError("実行中のプロセスを確認できなかったため、AIの一時ファイルは残しました。") }
        let commands = String(decoding: listed.data, as: UTF8.self).split(separator: "\n").compactMap { line -> String? in
            let row = line.trimmingCharacters(in: .whitespaces).split(separator: " ", maxSplits: 1)
            guard row.count == 2, let pid = Int32(row[0]), pid != own else { return nil }
            return String(row[1])
        }
        let files = try CommandOutput.run("/usr/sbin/lsof", ["-nP", "-Fn", "-u", String(getuid())], timeoutSeconds: 90)
        guard files.code == 0 || (files.code == 1 && !files.data.isEmpty) else {
            throw CleanupError("使用中のファイルを確認できなかったため、AIの一時ファイルは残しました。")
        }
        let open = String(decoding: files.data, as: UTF8.self).split(separator: "\n").compactMap { line -> String? in
            line.hasPrefix("n/") ? String(line.dropFirst()) : nil
        }
        var live = Set<String>()
        for name in (try? FileManager.default.contentsOfDirectory(atPath: sessions)) ?? [] where name.hasSuffix(".json") {
            guard let data = FileManager.default.contents(atPath: sessions + "/" + name),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let pid = (object["pid"] as? NSNumber)?.int32Value, let id = object["sessionId"] as? String,
                  kill(pid, 0) == 0 || errno == EPERM else { continue }
            live.insert(id)
        }
        return AIActivity(openPaths: open, commands: commands, liveSessionIDs: live)
    }
}
