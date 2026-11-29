import CareCore
import Darwin
import Foundation

private func printError(_ value: String) {
    FileHandle.standardError.write(Data((value + "\n").utf8))
}

private func retryLock<T>(_ action: () throws -> T) throws -> T {
    while true {
        do { return try action() }
        catch let error as POSIXError where error.code == .EAGAIN {
            // Re-enter at the end of the contention interval; Ctrl-C retains its normal behavior.
            usleep(UInt32.random(in: 150_000...350_000))
        }
    }
}

let gate = JobGate()
var arguments = Array(CommandLine.arguments.dropFirst())
do {
    if arguments == ["--status"] {
        let snapshot = try retryLock { try gate.snapshot() }
        print("実行中 \(snapshot.running.count)/\(snapshot.configuration.maxConcurrent) 件・待機 \(snapshot.waiting.count) 件")
        for item in snapshot.running { print("実行中  \(item.pid)  \(item.command)") }
        for item in snapshot.waiting { print("待機中  \(item.pid)  \(item.command)") }
        exit(0)
    }
    if arguments.isEmpty || arguments == ["--help"] || arguments == ["-h"] {
        print("使い方: care-run [--] コマンド [引数…]\n例: care-run codex\n状態確認: care-run --status")
        exit(arguments.isEmpty ? 64 : 0)
    }
    if arguments.first == "--" { arguments.removeFirst() }
    guard let command = arguments.first, !command.isEmpty else { printError("コマンドを指定してください。"); exit(64) }
    let id = try retryLock { try gate.enqueue(command: command) }
    let monitor = ResourceMonitor()
    var lastReason = ""
    repeat {
        let sample = monitor.sample()
        let decision = try retryLock { try gate.admit(id, sample: sample) }
        if case .waiting(let reason) = decision {
            if isatty(STDERR_FILENO) != 0, reason != lastReason {
                printError("care-run: \(reason)（待機を中止するには Ctrl-C）")
                lastReason = reason
            }
            usleep(UInt32.random(in: 1_300_000...1_700_000))
            continue
        }

        // exec keeps the caller's environment, process group, controlling TTY and exit semantics.
        guard setenv("MAC_RESOURCE_CARE_MANAGED", "1", 1) == 0 else {
            try? gate.withdraw(id)
            throw POSIXError(.ENOMEM)
        }
        var argv = arguments.map { strdup($0) } + [nil]
        let valid = argv.dropLast().allSatisfy { $0 != nil }
        if valid { execvp(command, &argv) }
        let failure = valid ? errno : ENOMEM
        for item in argv { free(item) }
        try? gate.withdraw(id)
        printError("care-run: \(command): \(String(cString: strerror(failure)))")
        exit(failure == ENOENT ? 127 : 126)
    } while true
} catch {
    printError("care-run: \(error.localizedDescription)")
    exit(1)
}
