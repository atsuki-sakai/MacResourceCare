import CareCore
import Darwin
import Foundation

// Older installations may still invoke this helper on every Codex lifecycle event.
let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.isEmpty {
    print("{}")
    fflush(stdout)
    // Accept a large event without closing the pipe while Codex is still writing it.
    // A caller holding stdin open also gets an immediate acknowledgement and a bounded idle wait.
    if isatty(STDIN_FILENO) == 0 {
        var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 32_768)
        while poll(&input, 1, 100) > 0 {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(STDIN_FILENO, $0.baseAddress, $0.count) }
            if count <= 0 { break }
        }
    }
} else {
    let helpers = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
    let integration = CodexHookIntegration(helpers: helpers)
    do {
        switch arguments {
        case ["--uninstall"]: try integration.setEnabled(false)
        case ["--status"]: break
        case ["--install"]:
            print("チャットの負荷表示はフック登録を必要としません。")
            exit(0)
        default:
            FileHandle.standardError.write(Data("care-codex-hook [--status | --uninstall]\n".utf8))
            exit(1)
        }
        print(try integration.isInstalled() ? "旧バージョンのフックが登録されています。" : "フックは登録されていません。")
    } catch {
        FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
        exit(1)
    }
}
