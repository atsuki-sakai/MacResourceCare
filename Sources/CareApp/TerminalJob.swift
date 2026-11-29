import AppKit
import CareCore
import Darwin
import Foundation

enum TerminalJob {
    static var helpers: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers") }
    static var runner: URL { helpers.appendingPathComponent("care-run") }

    static func shellWord(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func createCommand(in temporaryDirectory: URL, runner: URL, workingDirectory: URL, provider: AIProvider) throws -> URL {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: runner.path) else {
            throw LaunchError("care-runが見つかりません。インストールしたアプリから開いてください。")
        }
        guard workingDirectory.isFileURL, try workingDirectory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw LaunchError("作業フォルダを選び直してください。")
        }
        let folder = temporaryDirectory.appendingPathComponent("MacResourceCare-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let command = folder.appendingPathComponent("Mac Resource Care.command")
        // Terminal reads this file asynchronously. Discard the launch script before executing the requested CLI.
        let script = """
        #!/bin/sh
        /bin/rm -f "$0"
        /bin/rmdir \(shellWord(folder.path))
        cd \(shellWord(workingDirectory.path)) || exit 1
        if [ -z "$PATH" ]; then PATH="/usr/bin:/bin"; fi
        export PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/Applications/Codex.app/Contents/Resources"
        exec \(shellWord(runner.path)) -- \(shellWord(provider.rawValue))

        """
        guard fm.createFile(atPath: command.path, contents: Data(script.utf8), attributes: [.posixPermissions: 0o700]) else {
            try? fm.removeItem(at: folder)
            throw LaunchError("ターミナル起動用の一時ファイルを作成できませんでした。")
        }
        return command
    }

    static func installShortcut(home: URL = FileManager.default.homeDirectoryForCurrentUser, runner: URL = runner) throws -> URL {
        guard FileManager.default.isExecutableFile(atPath: runner.path) else {
            throw LaunchError("care-runが見つかりません。インストールしたアプリから開いてください。")
        }
        let directoryFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        func verifyOwner(_ fd: Int32) throws {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
                throw LaunchError("配置先フォルダの所有者と書き込み権限を確認してください。")
            }
        }
        func openDirectory(_ name: String, inside parent: Int32) throws -> Int32 {
            if mkdirat(parent, name, 0o755) != 0 && errno != EEXIST {
                throw LaunchError("~/.local/bin を作成できません。フォルダのアクセス権を確認してください。")
            }
            let fd = openat(parent, name, directoryFlags)
            guard fd >= 0 else { throw LaunchError("~/.local/bin には自分が所有する実フォルダを指定してください。") }
            do { try verifyOwner(fd) }
            catch { close(fd); throw error }
            return fd
        }

        let homeFD = Darwin.open(home.path, directoryFlags)
        guard homeFD >= 0 else { throw LaunchError("ホームフォルダを開けません。") }
        defer { close(homeFD) }
        try verifyOwner(homeFD)
        let localFD = try openDirectory(".local", inside: homeFD)
        defer { close(localFD) }
        let binFD = try openDirectory("bin", inside: localFD)
        defer { close(binFD) }

        let directory = home.appendingPathComponent(".local/bin", isDirectory: true)
        let shortcut = directory.appendingPathComponent("care-run")
        if symlinkat(runner.path, binFD, "care-run") == 0 { return shortcut }
        guard errno == EEXIST else { throw LaunchError("ショートカットを作成できませんでした。") }
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let count = readlinkat(binFD, "care-run", &buffer, buffer.count)
        if count > 0, count < buffer.count {
            let target = URL(fileURLWithPath: String(decoding: buffer.prefix(count), as: UTF8.self), relativeTo: directory)
            if target.resolvingSymlinksInPath().path == runner.resolvingSymlinksInPath().path { return shortcut }
        }
        throw LaunchError("~/.local/bin/care-run は別の項目で使用されています。下の実行例でアプリ内のcare-runを使えます。")
    }

    @MainActor
    static func open(_ provider: AIProvider, workingDirectory: URL) async throws {
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app", isDirectory: true)
        let command = try createCommand(in: FileManager.default.temporaryDirectory, runner: runner,
                                        workingDirectory: workingDirectory, provider: provider)
        do {
            _ = try await NSWorkspace.shared.open([command], withApplicationAt: terminal, configuration: .init())
        } catch {
            try? FileManager.default.removeItem(at: command.deletingLastPathComponent())
            throw error
        }
    }

    private struct LaunchError: LocalizedError {
        let errorDescription: String?
        init(_ description: String) { errorDescription = description }
    }
}
