import Darwin
import Foundation

public enum WorkloadState: Sendable {
    case measuring, ready, wait
}

public enum MemoryPressure: String, Sendable {
    case normal = "通常"
    case warning = "警告"
    case critical = "高い"
    case unknown = "計測できません"

    static func read() -> MemoryPressure {
        var level: UInt32 = 0
        var length = MemoryLayout.size(ofValue: level)
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &length, nil, 0) == 0,
              length == MemoryLayout.size(ofValue: level) else { return .unknown }
        switch UInt(level) {
        case DispatchSource.MemoryPressureEvent.normal.rawValue: return .normal
        case DispatchSource.MemoryPressureEvent.warning.rawValue: return .warning
        case DispatchSource.MemoryPressureEvent.critical.rawValue: return .critical
        default: return .unknown
        }
    }
}

public struct WorkloadAdvice: Sendable {
    public let state: WorkloadState
    public let reason: String
    public let averageCPU: Double?
    public let memoryPressure: MemoryPressure
    public let processes: [WorkloadProcessGroup]?

    public var shortLabel: String {
        switch state {
        case .measuring: return "計測中"
        case .ready: return "依頼可"
        case .wait: return "依頼は待つ"
        }
    }

    public var title: String {
        switch state {
        case .measuring: return "新しいチャットを始める余裕を確認中"
        case .ready: return "新しいチャットへ依頼できる余裕があります"
        case .wait: return "新しいチャットへの依頼は待つのがおすすめです"
        }
    }

    public static let measuring = WorkloadAdvice(
        state: .measuring, reason: "Mac全体のCPU使用率とメモリプレッシャーを計測しています。",
        averageCPU: nil, memoryPressure: .unknown, processes: nil
    )

    public static func measure(recentCPUs: [Double?]) async -> WorkloadAdvice {
        await Task.detached(priority: .utility) {
            assess(recentCPUs: recentCPUs, pressure: MemoryPressure.read(), processes: WorkloadProcessGroup.read())
        }.value
    }

    static func assess(recentCPUs: [Double?], pressure: MemoryPressure, processes: [WorkloadProcessGroup]?) -> WorkloadAdvice {
        let recent = recentCPUs.suffix(3).compactMap { $0 }.filter { (0...100).contains($0) }
        let average = recent.count == 3 ? recent.reduce(0, +) / 3 : nil
        let state: WorkloadState
        let reason: String
        if pressure == .critical || pressure == .warning {
            state = .wait
            reason = "macOSのメモリプレッシャーが「" + pressure.rawValue + "」です。通常に戻ってから依頼すると、作業が重なりにくくなります。"
        } else if let average, average >= 85, recent.allSatisfy({ $0 >= 80 }) {
            state = .wait
            reason = "Mac全体のCPU使用率が直近3回とも80%以上で、平均は" + String(format: "%.0f%%", average) + "です。"
        } else if pressure == .unknown {
            state = .measuring
            reason = "macOSのメモリプレッシャーを取得できず、空き状況を判定できません。"
        } else if let average, average < 85, let latest = recent.last, latest < 85 {
            state = .ready
            reason = "CPU使用率の直近3回の平均は" + String(format: "%.0f%%", average) + "で、メモリプレッシャーは通常です。"
        } else {
            state = .measuring
            reason = average == nil ? "CPU使用率の計測が3回そろうまでお待ちください。" : "CPU使用率が変動しています。高い負荷が続くか確認しています。"
        }
        return WorkloadAdvice(state: state, reason: reason, averageCPU: average, memoryPressure: pressure, processes: processes)
    }
}

public struct WorkloadProcessGroup: Sendable, Identifiable, Equatable {
    public var id: String { name }
    public let name: String
    public let count: Int

    static func read() -> [WorkloadProcessGroup]? {
        let task = Process(), pipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        // Request executable paths without arguments, prompts or environment variables.
        task.arguments = ["-U", String(getuid()), "-o", "pcpu=,comm="]
        task.environment = ["LC_ALL": "C"]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return nil }
        return groups(in: text)
    }

    static func groups(in listing: String) -> [WorkloadProcessGroup] {
        var counts = [String: Int]()
        for line in listing.split(separator: "\n") {
            let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard fields.count == 2, let cpu = Double(fields[0]), cpu.isFinite, cpu >= 5 else { continue }
            let path = fields[1].trimmingCharacters(in: .whitespaces).lowercased()
            let name = URL(fileURLWithPath: path).lastPathComponent
            let group: String
            if ["codex", "codex-cli", "codex-app-server"].contains(name)
                || (path.contains("/contents/") && (path.contains("/codex.app/") || name.hasPrefix("codex (aperitif"))) {
                group = "Codex"
            } else if name == "claude" || name == "claude-code" || path.contains("/claude.app/contents/") {
                group = "Claude"
            } else if ["cargo", "rustc", "rustdoc", "rust-analyzer"].contains(name) {
                group = "Rust / Cargo"
            } else if ["xcodebuild", "xcbuildservice", "swift-build", "swift-frontend", "swiftc",
                       "clang", "clang++", "cc1", "ninja", "make", "cmake", "ld", "ld64"].contains(name) {
                group = "ビルドツール"
            } else { continue }
            counts[group, default: 0] += 1
        }
        return counts.map { WorkloadProcessGroup(name: $0.key, count: $0.value) }.sorted { $0.name < $1.name }
    }
}
