import CareCore
import CryptoKit
import Darwin
import Foundation

// Decode only lifecycle identifiers. Never persist prompts, arguments or transcript paths.
private struct Event: Decodable {
    let hook_event_name: String
    let session_id: String
    let turn_id: String?
    let agent_id: String?
}

private struct Failure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private func key(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
}

private func codexOwner() throws -> pid_t {
    var pid = getppid()
    for _ in 0..<24 where pid > 1 {
        var path = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(pid, &path, UInt32(path.count)) > 0 {
            let name = URL(fileURLWithPath: String(cString: path)).lastPathComponent.lowercased()
            if ["codex", "codex-cli", "codex-app-server", "chatgpt"].contains(name) { return pid }
        }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { break }
        pid = Int32(info.pbi_ppid)
    }
    throw Failure(message: "Codexの実行プロセスを確認できません。")
}

private func handle(_ event: Event) throws {
    guard ProcessInfo.processInfo.environment["MAC_RESOURCE_CARE_MANAGED"] != "1",
          !event.session_id.isEmpty, event.agent_id == nil else { return }
    let gate = JobGate()
    let session = key(event.session_id)
    let turn = event.turn_id.flatMap { $0.isEmpty ? nil : key($0) }
    switch event.hook_event_name {
    case "UserPromptSubmit":
        guard let turn else { throw Failure(message: "CodexのターンIDを確認できません。") }
        let owner = try codexOwner()
        let id = try gate.enqueueTurn(session: session, turn: turn)
        var retained = false
        defer { if !retained { try? gate.withdraw(id) } }
        let monitor = ResourceMonitor()
        // Stop before Codex's 600-second hook timeout. A timeout in a hook host
        // can permit the prompt, so return an explicit block while still alive.
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(570))
        repeat {
            if try gate.admit(id, sample: monitor.sample()) == .admitted {
                try gate.retainTurn(id, owner: owner)
                retained = true
                return
            }
            Thread.sleep(forTimeInterval: 1)
        } while clock.now < deadline
        throw Failure(message: "実行待ちが9分30秒に達しました。実行管理画面を確認して再送してください。")
    case "Stop", "Interrupt":
        if let turn { try gate.finishTurn(session: session, turn: turn) }
    case "SessionEnd":
        try gate.finishTurn(session: session, turn: nil)
    case "PreToolUse":
        if let turn { try gate.touchTurn(session: session, turn: turn) }
    default: break
    }
}

var eventName = ""
do {
    if CommandLine.arguments.count > 1 {
        let helpers = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        let integration = CodexHookIntegration(helpers: helpers)
        switch Array(CommandLine.arguments.dropFirst()) {
        case ["--install"]: try integration.setEnabled(true)
        case ["--uninstall"]: try integration.setEnabled(false)
        case ["--status"]: break
        default: throw Failure(message: "使い方: care-codex-hook [--install | --uninstall | --status]")
        }
        print(try integration.isInstalled() ? "Codex連携は登録済みです。" : "Codex連携はオフです。")
        exit(0)
    }
    // FileHandle.read(upToCount:) on a pipe may return just one available chunk.
    let input = FileHandle.standardInput.readDataToEndOfFile()
    let event = try JSONDecoder().decode(Event.self, from: input)
    eventName = event.hook_event_name
    try handle(event)
    print("{}")
} catch {
    let reason = "Mac Resource Care: " + error.localizedDescription
    if eventName == "UserPromptSubmit" {
        let json = try! JSONEncoder().encode(["decision": "block", "reason": reason])
        FileHandle.standardOutput.write(json)
    } else {
        // Stop hooks interpret exit 2 as a request to continue the model's turn.
        FileHandle.standardError.write(Data((reason + "\n").utf8))
        exit(1)
    }
}
