import Darwin
import Foundation

public struct JobGateConfiguration: Codable, Equatable, Sendable {
    public var maxConcurrent: Int
    public var cpuCeiling: Double
    public var memoryFloorGiB: Double

    public init(maxConcurrent: Int = 2, cpuCeiling: Double = 90, memoryFloorGiB: Double = 0.5) {
        self.maxConcurrent = maxConcurrent
        self.cpuCeiling = cpuCeiling
        self.memoryFloorGiB = memoryFloorGiB
    }

    fileprivate func validate() throws {
        guard (1...32).contains(maxConcurrent), (1...100).contains(cpuCeiling),
              (0...128).contains(memoryFloorGiB) else {
            throw GateError("同時実行数・CPU上限・空きメモリ下限を設定範囲内で指定してください。")
        }
    }
}

public struct JobGateEntry: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let command: String
    public fileprivate(set) var pid: Int32
    public let queuedAt: Date
    fileprivate var startedSeconds: UInt64
    fileprivate var startedMicros: UInt64
    fileprivate var running: Bool
    fileprivate var turn: TurnLease?
}

fileprivate struct TurnLease: Codable, Equatable, Sendable {
    let session: String
    let turn: String
    var lastTouch: Date?
}

public struct JobGateSnapshot: Sendable {
    public let configuration: JobGateConfiguration
    public let running: [JobGateEntry]
    public let waiting: [JobGateEntry]
}

public enum JobAdmission: Equatable, Sendable {
    case admitted
    case waiting(String)
}

private struct GateState: Codable, Equatable {
    var configuration = JobGateConfiguration()
    var entries = [JobGateEntry]()
}

private struct GateError: LocalizedError {
    var errorDescription: String?
    init(_ detail: String) { errorDescription = detail }
}

/// One FIFO per login user. The runner replaces itself with the admitted command
/// via execvp, so its PID and creation time survive across exec, even if a program closes all file descriptors.
public struct JobGate: Sendable {
    private let directory: URL?

    public init() {
        if let path = ProcessInfo.processInfo.environment["MAC_RESOURCE_CARE_STATE_DIR"] {
            directory = path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true) : nil
        } else {
            directory = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Mac Resource Care/JobGate", isDirectory: true)
        }
    }

    init(directory: URL) { self.directory = directory }

    public func snapshot() throws -> JobGateSnapshot {
        try transaction { state in
            JobGateSnapshot(configuration: state.configuration,
                            running: state.entries.filter(\.running),
                            waiting: state.entries.filter { !$0.running })
        }
    }

    public func configure(_ configuration: JobGateConfiguration) throws {
        try configuration.validate()
        try transaction { $0.configuration = configuration }
    }

    public func enqueue(command: String) throws -> UUID {
        try enqueue(command: command, pid: getpid())
    }

    func enqueue(command: String, pid: Int32) throws -> UUID {
        guard pid > 0, let process = Self.info(pid) else { throw GateError("プロセスの起動時刻を確認できません。") }
        let basename = URL(fileURLWithPath: command).lastPathComponent
        let name = String(basename.components(separatedBy: .controlCharacters).joined().prefix(120))
        guard !name.isEmpty else { throw GateError("実行するコマンドを指定してください。") }
        return try transaction { state in
            // A child waiting for its own ancestor's slot can deadlock all configured slots.
            let ancestors = Self.ancestors(pid, parent: Int32(process.pbi_ppid))
            guard !state.entries.contains(where: { $0.turn == nil && ancestors.contains($0.pid) }) else {
                throw GateError("この処理はすでに care-run の管理下にあります。子コマンドは直接起動してください。")
            }
            let entry = JobGateEntry(id: UUID(), command: name, pid: pid, queuedAt: Date(),
                                     startedSeconds: process.pbi_start_tvsec,
                                     startedMicros: process.pbi_start_tvusec, running: false)
            state.entries.append(entry)
            return entry.id
        }
    }

    private static func ancestors(_ pid: Int32, parent: Int32) -> Set<Int32> {
        var seen: Set<Int32> = [pid]
        var next = parent
        while next > 1, seen.insert(next).inserted, let info = info(next) { next = Int32(info.pbi_ppid) }
        return seen
    }

    /// Hook identifiers are opaque hashes. One conversation may submit many turns through the same host.
    public func enqueueTurn(session: String, turn: String) throws -> UUID {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        guard [session, turn].allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 && $0.unicodeScalars.allSatisfy(allowed.contains) }),
              let process = Self.info(getpid()) else { throw GateError("ターンの識別情報を確認できません。") }
        return try transaction { state in
            if let entry = state.entries.first(where: { $0.turn?.session == session && $0.turn?.turn == turn }) {
                return entry.id
            }
            state.entries.removeAll { $0.turn?.session == session }
            let entry = JobGateEntry(id: UUID(), command: "Codex ターン", pid: getpid(), queuedAt: Date(),
                                     startedSeconds: process.pbi_start_tvsec, startedMicros: process.pbi_start_tvusec,
                                     running: false, turn: TurnLease(session: session, turn: turn))
            state.entries.append(entry)
            return entry.id
        }
    }

    /// Transfer a reservation to the host before its short-lived prompt hook exits.
    public func retainTurn(_ id: UUID, owner: Int32) throws {
        guard owner > 1, let process = Self.info(owner), process.pbi_uid == getuid() else {
            throw GateError("ターンを実行するプロセスを確認できません。")
        }
        try transaction { state in
            guard let i = state.entries.firstIndex(where: { $0.id == id && $0.running && $0.turn != nil }) else {
                throw GateError("承認済みのターンが見つかりません。")
            }
            if state.entries[i].turn?.lastTouch == nil {
                state.entries[i].pid = owner
                state.entries[i].startedSeconds = process.pbi_start_tvsec
                state.entries[i].startedMicros = process.pbi_start_tvusec
            }
            state.entries[i].turn?.lastTouch = Date()
        }
    }

    public func finishTurn(session: String, turn: String?) throws {
        try transaction { state in
            state.entries.removeAll { entry in
                entry.turn?.session == session && (turn == nil || entry.turn?.turn == turn)
            }
        }
    }

    public func finishAllTurns() throws {
        try transaction { $0.entries.removeAll { $0.turn != nil } }
    }

    public func touchTurn(session: String, turn: String) throws {
        try transaction { state in
            if let i = state.entries.firstIndex(where: { $0.turn?.session == session && $0.turn?.turn == turn }),
               state.entries[i].turn?.lastTouch != nil {
                state.entries[i].turn?.lastTouch = Date()
            }
        }
    }

    /// Returns a slot only after the reservation has been committed under the same lock as the checks.
    public func admit(_ id: UUID, sample: ResourceSample) throws -> JobAdmission {
        try transaction { state in
            guard let index = state.entries.firstIndex(where: { $0.id == id }) else {
                throw GateError("待機登録を確認できません。")
            }
            if state.entries[index].running { return .admitted }
            guard state.entries.firstIndex(where: { !$0.running }) == index else {
                return .waiting("先に登録したジョブを待っています")
            }
            let config = state.configuration
            guard state.entries.filter(\.running).count < config.maxConcurrent else {
                return .waiting("同時実行数の上限 \(config.maxConcurrent) 件に達しています")
            }
            if config.cpuCeiling < 100 {
                guard let cpu = sample.cpuPercent, (0...100).contains(cpu) else {
                    return .waiting("CPUの計測を待っています")
                }
                if cpu >= config.cpuCeiling { return .waiting("CPU使用率が上限以上です") }
            }
            if config.memoryFloorGiB > 0 {
                guard let memory = sample.availableMemoryBytes else { return .waiting("空きメモリの計測を待っています") }
                if Double(memory) < config.memoryFloorGiB * 1_073_741_824 { return .waiting("空きメモリが下限を下回っています") }
            }
            state.entries[index].running = true
            return .admitted
        }
    }

    public func withdraw(_ id: UUID) throws {
        try transaction { $0.entries.removeAll { $0.id == id } }
    }

    private static func info(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }

    private static func finished(_ entry: JobGateEntry) -> Bool {
        if let touched = entry.turn?.lastTouch, Date().timeIntervalSince(touched) >= 2 * 60 * 60 { return true }
        if let p = info(entry.pid) {
            // A zombie cannot execute work even if its parent has yet to reap it.
            return p.pbi_status == UInt32(SZOMB) || p.pbi_start_tvsec != entry.startedSeconds
                || p.pbi_start_tvusec != entry.startedMicros
        }
        // An inaccessible process is not evidence of termination.
        return kill(entry.pid, 0) == -1 && errno == ESRCH
    }

    private func transaction<T>(_ body: (inout GateState) throws -> T) throws -> T {
        guard let directory else { throw GateError("キューの保存先は絶対パスで指定してください。") }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var directoryInfo = stat()
        guard lstat(directory.path, &directoryInfo) == 0, directoryInfo.st_mode & S_IFMT == S_IFDIR,
              directoryInfo.st_uid == getuid(), directoryInfo.st_mode & 0o022 == 0 else {
            throw GateError("実行キューの保存先とアクセス権を確認してください。")
        }
        let lock = Darwin.open(directory.appendingPathComponent("queue.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(lock) }
        // Avoid hanging the menu bar if another process is suspended in a transaction.
        let deadline = DispatchTime.now().uptimeNanoseconds + 300_000_000
        while flock(lock, LOCK_EX | LOCK_NB) == -1 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard DispatchTime.now().uptimeNanoseconds < deadline else { throw POSIXError(.EAGAIN) }
            usleep(10_000)
        }
        defer { flock(lock, LOCK_UN) }
        let url = directory.appendingPathComponent("queue-v1.json")
        let previous: GateState
        do {
            previous = try JSONDecoder().decode(GateState.self, from: Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            previous = GateState()
        }
        try previous.configuration.validate()
        var state = previous
        state.entries.removeAll(where: Self.finished)
        let result = try body(&state)
        if state != previous { try JSONEncoder().encode(state).write(to: url, options: .atomic) }
        return result
    }
}
