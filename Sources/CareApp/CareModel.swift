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
        case .mergedWorktree: return "他のブランチの統合済みワークツリー"
        case .projectBuildCache: return "プロジェクトのビルドキャッシュ"
        case .rustBuildCache: return "Rustのビルド生成物"
        case .aiTemporaryFiles: return "Claude Code・Codexの一時ファイル"
        }
    }

    var icon: String {
        switch self {
        case .packageCache: return "shippingbox"
        case .compilerCache: return "hammer"
        case .dockerBuildCache: return "square.stack.3d.up"
        case .dockerImage: return "shippingbox.fill"
        case .databaseBackup: return "externaldrive"
        case .gitWorktree, .mergedWorktree: return "arrow.triangle.branch"
        case .projectBuildCache: return "wrench.and.screwdriver"
        case .rustBuildCache: return "shippingbox"
        case .aiTemporaryFiles: return "sparkles"
        }
    }

    var usesRepository: Bool {
        self == .gitWorktree || self == .mergedWorktree || self == .projectBuildCache || self == .rustBuildCache
    }

    var supportsImmediateCleanup: Bool { self != .databaseBackup && self != .projectBuildCache }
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
    var additionalProjectFolders: [URL] = []
    var rustDays: Int?
    var provider = AIProvider.codex
}

extension Preferences {
    var projectFolders: [URL] {
        get {
            var paths = Set<String>()
            return ([projectFolder].compactMap { $0 } + additionalProjectFolders)
                .filter { $0.isFileURL && paths.insert($0.standardizedFileURL.path).inserted }
        }
        set {
            projectFolder = newValue.first
            additionalProjectFolders = Array(newValue.dropFirst())
        }
    }

    func age(for kind: CleanupKind) -> Int {
        if kind == .rustBuildCache { return rustDays ?? days }
        // Dumps and individual build files are moved to the Trash and are only compared after a day.
        return kind == .databaseBackup || kind == .projectBuildCache ? max(1, days) : days
    }

    var ageDescription: String {
        let standard = days == 0 ? "経過日数を問わない項目" : "\(days)日以上経過した項目"
        guard kinds.contains(.rustBuildCache), let rustDays, rustDays != days else { return standard }
        let rust = rustDays == 0 ? "Rust生成物は使用終了後から対象" : "Rust生成物は\(rustDays)日以上"
        return kinds == [.rustBuildCache] ? rust : "\(standard)（\(rust)）"
    }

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
        additionalProjectFolders = try stored.decodeIfPresent([URL].self, forKey: .additionalProjectFolders) ?? []
        rustDays = try stored.decodeIfPresent(Int.self, forKey: .rustDays)
        provider = try stored.decode(AIProvider.self, forKey: .provider)
    }
}

protocol CleanupServicing: Sendable {
    func scan(kinds: Set<CleanupKind>, minimumAgeDays: Int, backupFolder: URL?) async throws -> [CleanupCandidate]
    func clean(_ candidate: CleanupCandidate, minimumAgeDays: Int, backupFolder: URL?,
               onProgress: CleanupProgressHandler?) async throws -> String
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

enum PanelTab: String, CaseIterable {
    case candidates = "掃除候補"
    case history = "掃除の履歴"
    case settings = "設定"
}

private enum ScanMode {
    case preview, automatic, diskGoal

    func age(for kind: CleanupKind, config: Preferences) -> Int {
        self == .diskGoal ? 0 : config.age(for: kind)
    }
}

private struct DiskCapacityUnavailable: LocalizedError {
    let errorDescription: String? = "空き容量を再計測できませんでした。"
}

@MainActor
final class CareModel: ObservableObject {
    static let historyLimit = 20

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
    @Published private(set) var isCPUPinned = false
    @Published private(set) var candidates: [CleanupCandidate] = []
    @Published private(set) var scanWarnings: [String] = []
    @Published private(set) var scannedRepositoryCount: Int?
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
    private let discoverRepositories: @Sendable () async throws -> (repositories: [URL], warnings: [String])
    private let readDiskSpace: () -> UInt64?
    private let defaults: UserDefaults
    private var task: Task<Void, Never>?
    private var timer: Timer?
    private var lastCPUObservation: Date?
    private var highCPUSince: Date?
    private var sourceProjects: [String: URL] = [:]

    init(defaults: UserDefaults = .standard,
         makeEngine: @escaping (URL?) -> any CleanupServicing = { CleanupEngine(projectFolder: $0) },
         reviewer: any CandidateReviewing = AIReviewer(),
         discoverRepositories: @escaping @Sendable () async throws -> (repositories: [URL], warnings: [String]) = {
             let result = try await RepositoryDiscovery.shared.scan()
             return (result.repositories, result.warnings)
         }, readDiskSpace: @escaping () -> UInt64? = ResourceMonitor.freeDiskBytes) {
        self.defaults = defaults
        self.makeEngine = makeEngine
        self.reviewer = reviewer
        self.discoverRepositories = discoverRepositories
        self.readDiskSpace = readDiskSpace
        policy = ThresholdPolicy(lastTrigger: defaults.object(forKey: "lastAutomatic") as? Date)
        prefs = defaults.data(forKey: "preferences.v1").flatMap { try? JSONDecoder().decode(Preferences.self, from: $0) } ?? Preferences()
        history = Array((defaults.data(forKey: "history.v1")
            .flatMap { try? JSONDecoder().decode([HistoryItem].self, from: $0) } ?? []).prefix(Self.historyLimit))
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
        trackCPULoad(at: now)
        guard prefs.automatic, !busy, !prefs.kinds.isEmpty else { return }
        if policy.shouldTrigger(sample: sample, cpuThreshold: prefs.cpu, memoryFloorGiB: prefs.memory,
                                diskFloorGiB: prefs.disk, now: now, cpuEnabled: prefs.cpuEnabled,
                                memoryEnabled: prefs.memoryEnabled, diskEnabled: prefs.diskEnabled) {
            defaults.set(now, forKey: "lastAutomatic")
            runScan(automatic: true)
        }
    }

    private func trackCPULoad(at now: Date) {
        if let previous = lastCPUObservation, !(0...12).contains(now.timeIntervalSince(previous)) {
            highCPUSince = nil
        }
        lastCPUObservation = now
        if let cpu = sample.cpuPercent, (90...100).contains(cpu) {
            if highCPUSince == nil { highCPUSince = now }
        } else {
            highCPUSince = nil
        }
        let pinned = highCPUSince.map { now.timeIntervalSince($0) >= 30 } ?? false
        if isCPUPinned != pinned { isCPUPinned = pinned }
    }

    private func clearCandidates() {
        scanned = false
        selected.removeAll()
        candidates.removeAll()
        scanWarnings.removeAll()
        sourceProjects.removeAll()
        scannedRepositoryCount = nil
    }

    private func scopes(for kind: CleanupKind, config: Preferences) -> [URL?] {
        kind.usesRepository ? config.projectFolders.map(Optional.some) : [nil]
    }

    private func engines(for config: Preferences) -> [URL?: any CleanupServicing] {
        let folders = Set(config.kinds.flatMap { scopes(for: $0, config: config) })
        return Dictionary(uniqueKeysWithValues: folders.map { ($0, makeEngine($0)) })
    }

    func project(for candidate: CleanupCandidate) -> URL? { sourceProjects[candidate.id] }

    var cleanupResult: String? {
        for item in history {
            if item.title.hasPrefix("掃除済み · ") { return item.detail }
            if item.title.hasPrefix("処理失敗 · ") { return "掃除に失敗しました。\(item.detail)" }
            if item.title.hasPrefix("AIが見送り · ") { return "AIの審査で見送りました。" }
            if item.title == "今すぐ掃除の結果" { return item.detail }
            if item.title == "処理を中断" { return item.detail }
        }
        return nil
    }

    func runScan(automatic: Bool = false) {
        startScan(mode: automatic ? .automatic : .preview)
    }

    var canRunGoalCleanup: Bool {
        guard !busy, prefs.diskEnabled, let free = sample.freeDiskBytes,
              prefs.diskGoalGB.isFinite, prefs.diskGoalGB >= 1 else { return false }
        return Double(free) / 1_000_000_000 < prefs.diskGoalGB && prefs.kinds.contains(where: \.supportsImmediateCleanup)
    }

    func runGoalCleanup() {
        guard canRunGoalCleanup else { return }
        startScan(mode: .diskGoal)
    }

    private func startScan(mode: ScanMode) {
        var config = prefs
        if mode == .diskGoal { config.kinds = config.kinds.filter(\.supportsImmediateCleanup) }
        guard !busy, !config.kinds.isEmpty else { return }
        clearCandidates()
        busy = true
        status = mode == .automatic ? "閾値に達したため候補を検索中…" : "掃除候補を検索中…"
        if mode == .automatic { log("自動掃除を開始", detail: "\(measurementLine) ／ \(config.ageDescription)") }
        if mode == .diskGoal { log("今すぐ掃除を開始", detail: measurementLine) }
        task = Task(priority: .utility) {
            defer {
                if mode == .diskGoal {
                    candidates.removeAll()
                    selected.removeAll()
                }
                busy = false
                task = nil
            }
            do {
                if mode == .diskGoal, try diskGoalReached(config.diskGoalGB) {
                    finishGoal("空き容量の目標を達成しています。")
                    return
                }
                var resolved = config
                if config.kinds.contains(where: { $0.usesRepository }) {
                    status = "このMacのGitリポジトリを検索中…"
                    do {
                        let result = try await discoverRepositories()
                        try Task.checkCancellation()
                        resolved.projectFolders = config.projectFolders + result.repositories
                        scanWarnings.append(contentsOf: result.warnings)
                    } catch {
                        try Task.checkCancellation()
                        scanWarnings.append("リポジトリの自動検出 · \(error.localizedDescription)")
                    }
                    scannedRepositoryCount = resolved.projectFolders.count
                    status = "Gitリポジトリ \(resolved.projectFolders.count)件・掃除候補を確認中…"
                }
                let engines = engines(for: resolved)
                var groups: [[CleanupCandidate]] = []
                if scannedRepositoryCount == 0 && scanWarnings.isEmpty { groups.append([]) }
                for kind in CleanupKind.allCases where config.kinds.contains(kind) {
                    let locations = scopes(for: kind, config: resolved)
                    for (index, folder) in locations.enumerated() {
                        try Task.checkCancellation()
                        if folder != nil {
                            status = "\(kind.label)・リポジトリ \(index + 1) / \(locations.count)件を確認中…"
                        } else {
                            status = "\(kind.label)の候補を検索中…"
                        }
                        guard let engine = engines[folder] else { throw ReviewBatchError.invalidSelection }
                        do {
                            let group = try await engine.scan(kinds: [kind], minimumAgeDays: mode.age(for: kind, config: config), backupFolder: config.backupFolder)
                            try Task.checkCancellation()
                            if let folder { for item in group { sourceProjects[item.id] = folder } }
                            groups.append(group)
                        } catch {
                            try Task.checkCancellation()
                            let location = folder.map { "（\($0.lastPathComponent)）" } ?? ""
                            let warning = "\(kind.label)\(location) · \(error.localizedDescription)"
                            scanWarnings.append(warning)
                            log("対象を検索できませんでした", detail: warning)
                        }
                    }
                }
                try Task.checkCancellation()
                if config.kinds.contains(.rustBuildCache), config.kinds.contains(.projectBuildCache) {
                    let redundant = CleanupCandidate.redundantBuildCacheIDs(in: groups.flatMap { $0 })
                    groups = groups.map { $0.filter { !redundant.contains($0.id) } }
                }
                var knownIDs = Set<String>()
                let found = groups.flatMap { $0 }.filter { knownIDs.insert($0.id).inserted }
                if mode == .diskGoal {
                    try await cleanTowardsGoal(found, config: config, engines: engines,
                                               fullSearchFailed: groups.isEmpty && !scanWarnings.isEmpty)
                    return
                }
                candidates = found
                scanned = true
                // Give each enabled category a turn within the per-review limit.
                var batch: [CleanupCandidate] = []
                for index in 0..<ReviewedCleanup.limit {
                    for group in groups where index < group.count && batch.count < ReviewedCleanup.limit {
                        if !batch.contains(where: { $0.id == group[index].id }) { batch.append(group[index]) }
                    }
                }
                selected = Set(batch.map(\.id))
                if groups.isEmpty {
                    status = "掃除候補を確認できませんでした"
                } else {
                    status = found.isEmpty ? "掃除候補はありません" : "掃除候補 \(found.count)件"
                }
                if !scanWarnings.isEmpty { status += "（\(scanWarnings.count)件の検索に失敗）" }
                if found.isEmpty {
                    let detail = groups.isEmpty
                        ? "選択したすべての対象で検索に失敗したため、候補の有無は不明です。"
                        : "検索条件は\(config.ageDescription)。検索できた範囲で、安全に掃除できる候補は0件でした。"
                    log(status, detail: [detail, diskGoalLine].compactMap { $0 }.joined(separator: " "))
                } else if mode == .automatic {
                    _ = try await apply(batch, config: config, engines: engines)
                }
            } catch { finishWith(error) }
        }
    }

    func reviewSelected() {
        guard !busy, !selected.isEmpty, selected.count <= ReviewedCleanup.limit else { return }
        let chosen = candidates.filter { selected.contains($0.id) }
        guard !chosen.isEmpty else { return }
        var config = prefs
        config.projectFolders = Array(Set(sourceProjects.values))
        busy = true
        task = Task(priority: .utility) {
            defer { busy = false; task = nil }
            do { _ = try await apply(chosen, config: config, engines: engines(for: config)) }
            catch { finishWith(error) }
        }
    }

    private func cleanTowardsGoal(_ found: [CleanupCandidate], config: Preferences,
                                  engines: [URL?: any CleanupServicing], fullSearchFailed: Bool) async throws {
        if fullSearchFailed {
            finishGoal("掃除候補を確認できませんでした。検索時の注意を開いてください。")
            return
        }
        let ordered = found.filter(\.contributesToHomeDisk).sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) }
        let batchCount = (ordered.count + ReviewedCleanup.limit - 1) / ReviewedCleanup.limit
        var totals = (cleaned: 0, skipped: 0, failed: 0)
        for (index, start) in stride(from: 0, to: ordered.count, by: ReviewedCleanup.limit).enumerated() {
            try Task.checkCancellation()
            if try diskGoalReached(config.diskGoalGB) { break }
            let batch = Array(ordered[start..<min(start + ReviewedCleanup.limit, ordered.count)])
            let result = try await apply(batch, config: config, engines: engines,
                                         goalBatch: "\(index + 1) / \(batchCount)")
            totals.cleaned += result.cleaned
            totals.skipped += result.skipped
            totals.failed += result.failed
        }
        let reached = try diskGoalReached(config.diskGoalGB)
        let result: String
        if reached { result = "空き容量の目標を達成しました。" }
        else if ordered.isEmpty { result = "安全に掃除できる候補は0件でした。" }
        else { result = "今回の候補の処理を終えました。目標には達していません。" }
        finishGoal("\(result) 掃除\(totals.cleaned)候補・見送り\(totals.skipped)候補・失敗\(totals.failed)候補。")
    }

    private func diskGoalReached(_ goal: Double) throws -> Bool {
        let bytes = readDiskSpace()
        sample = ResourceSample(cpuPercent: sample.cpuPercent, availableMemoryBytes: sample.availableMemoryBytes,
                                freeDiskBytes: bytes)
        guard let bytes else { throw DiskCapacityUnavailable() }
        return Double(bytes) / 1_000_000_000 >= goal
    }

    private func finishGoal(_ message: String) {
        status = message
        log("今すぐ掃除の結果", detail: [message, diskGoalLine].compactMap { $0 }.joined(separator: " "))
    }

    private func apply(_ chosen: [CleanupCandidate], config: Preferences, engines: [URL?: any CleanupServicing],
                       goalBatch: String? = nil) async throws -> (cleaned: Int, skipped: Int, failed: Int) {
        let mode: ScanMode = goalBatch == nil ? .preview : .diskGoal
        status = "\(config.provider.label)で\(chosen.count)件を審査中…"
        if let goalBatch { status += "（\(goalBatch)）" }
        var cleaned = 0
        var skipped = 0
        var failed = 0
        try await ReviewedCleanup.run(candidates: chosen, approve: { [reviewer] batch in
            try await reviewer.approve(batch, provider: config.provider)
        }, shouldContinue: { [self] in
            if goalBatch == nil { return true }
            return try !diskGoalReached(config.diskGoalGB)
        }, clean: { [self] candidate in
            try Task.checkCancellation()
            status = "掃除中… \(candidate.title)"
            guard let engine = engines[sourceProjects[candidate.id]] else { throw ReviewBatchError.invalidSelection }
            return try await engine.clean(candidate, minimumAgeDays: mode.age(for: candidate.kind, config: config),
                                          backupFolder: config.backupFolder, onProgress: { [weak self] completed, total in
                await self?.showCleanupProgress(completed, total: total, title: candidate.title)
            })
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
        if goalBatch == nil {
            status = "掃除 \(cleaned)候補・見送り \(skipped)候補・失敗 \(failed)候補"
            log("審査完了", detail: "\(config.provider.label) ／ \(status)")
        }
        return (cleaned, skipped, failed)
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
        history = Array(history.prefix(Self.historyLimit))
        if let data = try? JSONEncoder().encode(history) { defaults.set(data, forKey: "history.v1") }
    }

    private func showCleanupProgress(_ completed: Int, total: Int, title: String) {
        guard !Task.isCancelled else { return }
        status = "掃除中… \(completed) / \(total)ファイルを処理済み\n\(title)"
    }

    func cancel() {
        guard let task else { return }
        task.cancel()
        status = "処理を中止しています…"
    }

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
