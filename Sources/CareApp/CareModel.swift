import AppKit
import CareCore
import SwiftUI

extension CleanupKind {
    var label: String {
        switch self {
        case .packageCache: return "Homebrewのダウンロードキャッシュ"
        case .compilerCache: return "Xcodeのコンパイルキャッシュ"
        case .dockerBuildCache: return "Dockerの未使用ビルドキャッシュ"
        case .dockerImage: return "Docker公式イメージ（未使用）"
        case .databaseBackup: return "ローカルDBの重複ダンプ"
        case .gitWorktree: return "不要なGitワークツリー"
        case .projectBuildCache: return "プロジェクトのビルドキャッシュ"
        }
    }

    var icon: String {
        switch self {
        case .packageCache: return "shippingbox"
        case .compilerCache: return "hammer"
        case .dockerBuildCache: return "square.stack.3d.up"
        case .dockerImage: return "shippingbox.fill"
        case .databaseBackup: return "externaldrive"
        case .gitWorktree: return "arrow.triangle.branch"
        case .projectBuildCache: return "wrench.and.screwdriver"
        }
    }
}

extension AIProvider {
    var label: String { self == .claude ? "Claude Code" : "Codex CLI" }
}

struct Preferences: Codable, Equatable {
    var automatic = false
    var cpuEnabled = true
    var memoryEnabled = true
    var diskEnabled = false
    var cpu = 90.0
    var memory = 1.0
    var disk = 10.0
    var days = 30
    var kinds: Set<CleanupKind> = [.packageCache, .compilerCache]
    var backupFolder: URL?
    var projectFolder: URL?
    var provider = AIProvider.codex
}

extension Preferences {
    // Stored preferences use GiB. Display and edit disk goals in decimal GB.
    var diskGoalGB: Double {
        get { disk * 1_073_741_824 / 1_000_000_000 }
        set { disk = newValue * 1_000_000_000 / 1_073_741_824 }
    }

    init(from decoder: Decoder) throws {
        let stored = try decoder.container(keyedBy: CodingKeys.self)
        automatic = try stored.decode(Bool.self, forKey: .automatic)
        cpuEnabled = try stored.decodeIfPresent(Bool.self, forKey: .cpuEnabled) ?? true
        memoryEnabled = try stored.decodeIfPresent(Bool.self, forKey: .memoryEnabled) ?? true
        diskEnabled = try stored.decodeIfPresent(Bool.self, forKey: .diskEnabled) ?? false
        cpu = try stored.decode(Double.self, forKey: .cpu)
        memory = try stored.decode(Double.self, forKey: .memory)
        disk = try stored.decode(Double.self, forKey: .disk)
        days = try stored.decode(Int.self, forKey: .days)
        kinds = try stored.decode(Set<CleanupKind>.self, forKey: .kinds)
        backupFolder = try stored.decodeIfPresent(URL.self, forKey: .backupFolder)
        projectFolder = try stored.decodeIfPresent(URL.self, forKey: .projectFolder)
        provider = try stored.decode(AIProvider.self, forKey: .provider)
    }
}

protocol CleanupServicing: Sendable {
    func scan(kinds: Set<CleanupKind>, minimumAgeDays: Int, backupFolder: URL?) async throws -> [CleanupCandidate]
    func clean(_ candidate: CleanupCandidate, minimumAgeDays: Int, backupFolder: URL?) async throws -> String
}

extension CleanupEngine: CleanupServicing {}

protocol CandidateReviewing: Sendable {
    func approve(_ candidates: [CleanupCandidate], provider: AIProvider) async throws -> Set<String>
}

extension AIReviewer: CandidateReviewing {}

struct HistoryItem: Codable, Identifiable {
    var id = UUID()
    var date = Date()
    let title: String
    let detail: String
}

enum PanelTab: String, CaseIterable { case candidates = "掃除候補", jobs = "ジョブ", history = "履歴", settings = "設定" }

@MainActor
final class CareModel: ObservableObject {
    @Published var prefs: Preferences {
        didSet {
            guard oldValue != prefs else { return }
            if let data = try? JSONEncoder().encode(prefs) { defaults.set(data, forKey: "preferences.v1") }
            policy = ThresholdPolicy(lastTrigger: defaults.object(forKey: "lastAutomatic") as? Date)
            task?.cancel()
            clearCandidates()
        }
    }
    @Published private(set) var sample: ResourceSample
    @Published private(set) var samples: [ResourceSample] = []
    @Published private(set) var candidates: [CleanupCandidate] = []
    @Published private(set) var scanWarnings: [String] = []
    @Published var selected: Set<String> = []
    @Published private(set) var scanned = false
    @Published private(set) var busy = false
    @Published private(set) var status = "監視中"
    @Published private(set) var history: [HistoryItem]
    @Published var tab: PanelTab = .candidates
    private let monitor = ResourceMonitor()
    private var policy = ThresholdPolicy()
    private let makeEngine: (URL?) -> any CleanupServicing
    private let reviewer: any CandidateReviewing
    private let defaults: UserDefaults
    private var task: Task<Void, Never>?
    private var timer: Timer?

    init(defaults: UserDefaults = .standard,
         makeEngine: @escaping (URL?) -> any CleanupServicing = { CleanupEngine(projectFolder: $0) },
         reviewer: any CandidateReviewing = AIReviewer()) {
        self.defaults = defaults
        self.makeEngine = makeEngine
        self.reviewer = reviewer
        policy = ThresholdPolicy(lastTrigger: defaults.object(forKey: "lastAutomatic") as? Date)
        prefs = defaults.data(forKey: "preferences.v1").flatMap { try? JSONDecoder().decode(Preferences.self, from: $0) } ?? Preferences()
        history = defaults.data(forKey: "history.v1").flatMap { try? JSONDecoder().decode([HistoryItem].self, from: $0) } ?? []
        sample = monitor.sample()
    }

    func startMonitoring() {
        guard timer == nil else { return }
        let next = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        next.tolerance = 0.3
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }

    func tick(sample reading: ResourceSample? = nil, now: Date = Date()) {
        sample = reading ?? monitor.sample()
        samples.append(sample)
        if samples.count > 36 { samples.removeFirst() }
        guard prefs.automatic, !busy, !prefs.kinds.isEmpty else { return }
        if policy.shouldTrigger(sample: sample, cpuThreshold: prefs.cpu, memoryFloorGiB: prefs.memory,
                                diskFloorGiB: prefs.disk, now: now, cpuEnabled: prefs.cpuEnabled,
                                memoryEnabled: prefs.memoryEnabled, diskEnabled: prefs.diskEnabled) {
            defaults.set(now, forKey: "lastAutomatic")
            runScan(automatic: true)
        }
    }

    private func clearCandidates() {
        scanned = false
        selected.removeAll()
        candidates.removeAll()
        scanWarnings.removeAll()
    }

    func runScan(automatic: Bool = false) {
        guard !busy, !prefs.kinds.isEmpty else { return }
        clearCandidates()
        busy = true
        let config = prefs
        status = automatic ? "閾値に達したため候補を検索中…" : "掃除候補を検索中…"
        if automatic { log("自動掃除を開始", detail: "\(measurementLine) ／ \(config.days)日以上経過した項目") }
        task = Task(priority: .utility) {
            defer { busy = false; task = nil }
            do {
                let engine = makeEngine(config.projectFolder)
                var groups: [[CleanupCandidate]] = []
                for kind in CleanupKind.allCases where config.kinds.contains(kind) {
                    try Task.checkCancellation()
                    do {
                        let group = try await engine.scan(kinds: [kind], minimumAgeDays: config.days, backupFolder: config.backupFolder)
                        groups.append(group)
                    } catch {
                        try Task.checkCancellation()
                        let warning = "\(kind.label) · \(error.localizedDescription)"
                        scanWarnings.append(warning)
                        log("対象を検索できませんでした", detail: warning)
                    }
                }
                try Task.checkCancellation()
                let found = groups.flatMap { $0 }
                candidates = found
                scanned = true
                // Give each enabled category a turn within the per-review limit.
                var batch: [CleanupCandidate] = []
                for index in 0..<ReviewedCleanup.limit {
                    for group in groups where index < group.count && batch.count < ReviewedCleanup.limit {
                        batch.append(group[index])
                    }
                }
                selected = Set(batch.map(\.id))
                if groups.isEmpty {
                    status = "掃除候補を確認できませんでした"
                } else {
                    status = found.isEmpty ? "掃除候補はありません" : "掃除候補 \(found.count)件"
                }
                if !scanWarnings.isEmpty { status += "（検索できなかった対象が\(scanWarnings.count)種類）" }
                if found.isEmpty {
                    let detail = groups.isEmpty
                        ? "選択したすべての対象で検索に失敗したため、候補の有無は不明です。"
                        : "検索できた対象で、\(config.days)日以上経過し、安全に掃除できると確認した候補は0件でした。"
                    log(status, detail: [detail, diskGoalLine].compactMap { $0 }.joined(separator: " "))
                } else if automatic {
                    try await apply(batch, config: config, engine: engine)
                }
            } catch { finishWith(error) }
        }
    }

    func reviewSelected() {
        guard !busy, !selected.isEmpty, selected.count <= ReviewedCleanup.limit else { return }
        let chosen = candidates.filter { selected.contains($0.id) }
        guard !chosen.isEmpty else { return }
        let config = prefs
        busy = true
        task = Task(priority: .utility) {
            defer { busy = false; task = nil }
            do { try await apply(chosen, config: config, engine: makeEngine(config.projectFolder)) }
            catch { finishWith(error) }
        }
    }

    private func apply(_ chosen: [CleanupCandidate], config: Preferences, engine: any CleanupServicing) async throws {
        status = "\(config.provider.label)で\(chosen.count)件を審査中…"
        var cleaned = 0
        var skipped = 0
        var failed = 0
        try await ReviewedCleanup.run(candidates: chosen, approve: { [reviewer] batch in
            try await reviewer.approve(batch, provider: config.provider)
        }, clean: { [self] candidate in
            try Task.checkCancellation()
            status = "掃除中… \(candidate.title)"
            return try await engine.clean(candidate, minimumAgeDays: config.days, backupFolder: config.backupFolder)
        }, record: { [self] candidate, outcome in
            switch outcome {
            case .cleaned(let message):
                cleaned += 1
                log("掃除済み · \(candidate.title)", detail: message)
            case .skipped:
                skipped += 1
                log("AIが見送り · \(candidate.title)", detail: config.provider.label)
            case .failed(let message):
                failed += 1
                log("処理失敗 · \(candidate.title)", detail: message)
            }
            candidates.removeAll { $0.id == candidate.id }
            selected.remove(candidate.id)
        })
        status = "掃除 \(cleaned)件・見送り \(skipped)件・失敗 \(failed)件"
        log("審査完了", detail: "\(config.provider.label) ／ \(status)")
    }

    private func finishWith(_ error: Error) {
        if error is CancellationError || Task.isCancelled {
            status = "処理を中止しました"
        } else {
            status = "処理を中断 · \(error.localizedDescription)"
        }
        log("処理を中断", detail: status)
    }

    private func log(_ title: String, detail: String) {
        history.insert(HistoryItem(title: title, detail: detail), at: 0)
        history = Array(history.prefix(100))
        if let data = try? JSONEncoder().encode(history) { defaults.set(data, forKey: "history.v1") }
    }

    func cancel() { task?.cancel() }

    var measurementLine: String {
        let disk = diskGoalLine ?? "空きディスク \(Self.diskCapacity(sample.freeDiskBytes))"
        return "CPU \(Self.cpuText(sample.cpuPercent)) ／ 空きメモリ \(Self.capacity(sample.availableMemoryBytes)) ／ \(disk)"
    }

    var diskGoalLine: String? {
        guard prefs.diskEnabled else { return nil }
        let goal = String(format: "%.1f GB", prefs.diskGoalGB)
        guard let bytes = sample.freeDiskBytes else { return "空きディスクは計測できませんでした（目標 \(goal)）" }
        let shortfall = prefs.diskGoalGB - Double(bytes) / 1_000_000_000
        let current = "空きディスク \(Self.diskCapacity(bytes)) ／ 目標 \(goal)"
        guard shortfall > 0 else { return "\(current)（達成）" }
        let amount = shortfall < 0.1 ? "0.1 GB未満" : String(format: "%.1f GB", shortfall)
        return "\(current)（あと\(amount)）"
    }

    static func diskCapacity(_ bytes: UInt64?) -> String {
        bytes.map { String(format: "%.1f GB", Double($0) / 1_000_000_000) } ?? "—"
    }

    static func cpuText(_ value: Double?) -> String {
        value.map { String(format: "%.0f%%", $0) } ?? "—"
    }

    static func capacity(_ bytes: UInt64?) -> String {
        bytes.map { String(format: "%.1f GiB", Double($0) / 1_073_741_824) } ?? "—"
    }
}
