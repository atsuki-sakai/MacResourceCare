import CareCore
import Combine
import XCTest
@testable import CareApp

private actor FakeEngine: CleanupServicing {
    let items: [CleanupCandidate]
    let unavailable: CleanupKind?
    private(set) var scanned: [Set<CleanupKind>] = []
    private(set) var cleaned: [String] = []
    private(set) var cleanAges: [Int] = []
    private(set) var scanAges: [Int] = []

    init(_ items: [CleanupCandidate], unavailable: CleanupKind? = nil) {
        self.items = items
        self.unavailable = unavailable
    }

    func scan(kinds: Set<CleanupKind>, minimumAgeDays: Int, backupFolder: URL?) async throws -> [CleanupCandidate] {
        scanned.append(kinds)
        scanAges.append(minimumAgeDays)
        if let unavailable, kinds.contains(unavailable) { throw CocoaError(.fileReadNoPermission) }
        return items.filter { kinds.contains($0.kind) }
    }

    func clean(_ candidate: CleanupCandidate, minimumAgeDays: Int, backupFolder: URL?,
               onProgress: CleanupProgressHandler?) async throws -> String {
        cleaned.append(candidate.id)
        cleanAges.append(minimumAgeDays)
        if candidate.kind == .rustBuildCache { await onProgress?(128, 256) }
        return "テストで移動を記録"
    }
}

private actor FakeReviewer: CandidateReviewing {
    let approved: Set<String>
    let started: XCTestExpectation?
    private var pending: CheckedContinuation<Void, Never>?
    private(set) var reviewed: [[String]] = []
    private(set) var providers: [AIProvider] = []

    init(approved: Set<String>, started: XCTestExpectation? = nil) {
        self.approved = approved
        self.started = started
    }

    func approve(_ candidates: [CleanupCandidate], provider: AIProvider) async throws -> Set<String> {
        reviewed.append(candidates.map(\.id))
        providers.append(provider)
        if let started {
            await withCheckedContinuation { continuation in
                pending = continuation
                started.fulfill()
            }
        }
        return approved
    }

    func finishReview() {
        pending?.resume()
        pending = nil
    }
}

@MainActor
final class CareModelTests: XCTestCase {
    private let highCPU = ResourceSample(cpuPercent: 95, availableMemoryBytes: 8 << 30, freeDiskBytes: 100 << 30)
    private let start = Date(timeIntervalSince1970: 1_900_000_000)

    private func makeDefaults() -> UserDefaults {
        let name = "MacResourceCare-tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return defaults
    }

    private func item(_ id: String, _ kind: CleanupKind = .packageCache) -> CleanupCandidate {
        CleanupCandidate(id: id, kind: kind, title: id, bytes: 4096)
    }

    private func tick(_ model: CareModel, seconds: Int, sample: ResourceSample? = nil) {
        model.tick(sample: sample ?? highCPU, now: start.addingTimeInterval(Double(seconds)))
    }

    private func onIdle(_ model: CareModel, _ waiting: XCTestExpectation) -> AnyCancellable {
        model.$busy.dropFirst().filter { !$0 }.prefix(1).sink { _ in waiting.fulfill() }
    }

    func testGoalCleanupIgnoresOrdinaryAgeForCacheAndStopsAtMeasuredTarget() async {
        let large = CleanupCandidate(id: "large", kind: .packageCache, title: "large", bytes: 30_000_000_000)
        let engine = FakeEngine([item("small"), large, item("backup", .databaseBackup)])
        let reviewer = FakeReviewer(approved: ["large", "small"])
        var readings: [UInt64] = [50_000_000_000, 50_000_000_000, 50_000_000_000, 200_000_000_000]
        let model = CareModel(defaults: makeDefaults(), makeEngine: { _ in engine }, reviewer: reviewer,
                              readDiskSpace: { readings.isEmpty ? 200_000_000_000 : readings.removeFirst() })
        model.prefs.diskGoalGB = 200
        model.prefs.diskEnabled = true
        model.prefs.days = 7
        model.prefs.kinds = [.packageCache, .databaseBackup]
        tick(model, seconds: 0)
        let done = expectation(description: "今すぐ掃除")
        let subscription = onIdle(model, done)

        model.runGoalCleanup()
        await fulfillment(of: [done], timeout: 10)
        subscription.cancel()

        let scanned = await engine.scanned, scanAges = await engine.scanAges
        let cleaned = await engine.cleaned, cleanAges = await engine.cleanAges
        let batches = await reviewer.reviewed
        XCTAssertEqual(scanned, [[.packageCache]])
        XCTAssertEqual(scanAges, [0])
        XCTAssertEqual(cleanAges, [0])
        XCTAssertEqual(cleaned, ["large"])
        XCTAssertEqual(batches, [["large", "small"]])
        XCTAssertEqual(model.prefs.days, 7)
        XCTAssertTrue(model.cleanupResult?.contains("目標を達成") == true)
        XCTAssertFalse(model.canRunGoalCleanup)
    }

    func testGoalCleanupProcessesMultipleReviewBatchesWhenCapacityRemainsLow() async {
        let items = (0...12).map { item("cache-\($0)") }
        let engine = FakeEngine(items)
        let reviewer = FakeReviewer(approved: [])
        let model = CareModel(defaults: makeDefaults(), makeEngine: { _ in engine }, reviewer: reviewer,
                              readDiskSpace: { 50_000_000_000 })
        model.prefs.diskGoalGB = 200
        model.prefs.diskEnabled = true
        model.prefs.kinds = [.packageCache]
        tick(model, seconds: 0)
        let done = expectation(description: "審査バッチを処理")
        let subscription = onIdle(model, done)

        model.runGoalCleanup()
        await fulfillment(of: [done], timeout: 10)
        subscription.cancel()

        let batches = await reviewer.reviewed
        let cleaned = await engine.cleaned
        XCTAssertEqual(batches.map(\.count), [12, 1])
        XCTAssertTrue(cleaned.isEmpty)
        XCTAssertTrue(model.cleanupResult?.contains("あと150.0 GB") == true)
    }

    func testPinnedCPURequiresThirtySecondsAndClearsOnMissingObservation() {
        let model = CareModel(defaults: makeDefaults())
        for t in stride(from: 0, to: 30, by: 5) {
            tick(model, seconds: t)
            XCTAssertFalse(model.isCPUPinned)
        }
        tick(model, seconds: 30)
        XCTAssertTrue(model.isCPUPinned)
        tick(model, seconds: 50)
        XCTAssertFalse(model.isCPUPinned)
        tick(model, seconds: 55, sample: ResourceSample(cpuPercent: nil, availableMemoryBytes: nil, freeDiskBytes: nil))
        XCTAssertFalse(model.isCPUPinned)
        for t in stride(from: 60, through: 90, by: 5) { tick(model, seconds: t) }
        XCTAssertTrue(model.isCPUPinned)
        tick(model, seconds: 95, sample: ResourceSample(cpuPercent: 60, availableMemoryBytes: nil, freeDiskBytes: nil))
        XCTAssertFalse(model.isCPUPinned)
    }

    func testAutomaticTriggersAtThirtySecondsAndContinuesAfterOneCategoryFails() async {
        let defaults = makeDefaults()
        let engine = FakeEngine([item("old", .compilerCache), item("keep", .compilerCache)], unavailable: .packageCache)
        let reviewer = FakeReviewer(approved: ["old"])
        let model = CareModel(defaults: defaults, makeEngine: { _ in engine }, reviewer: reviewer)
        XCTAssertFalse(model.prefs.automatic)
        XCTAssertTrue(model.prefs.cpuEnabled)
        XCTAssertTrue(model.prefs.memoryEnabled)
        XCTAssertFalse(model.prefs.diskEnabled)
        for seconds in stride(from: 0, through: 60, by: 5) { tick(model, seconds: seconds) }
        XCTAssertNil(defaults.object(forKey: "lastAutomatic"))
        XCTAssertTrue(model.history.isEmpty)

        model.prefs.automatic = true
        for seconds in stride(from: 100, to: 130, by: 5) { tick(model, seconds: seconds) }
        let before = await engine.scanned
        XCTAssertTrue(before.isEmpty)
        XCTAssertFalse(model.busy)
        let done = expectation(description: "自動掃除が完了")
        let subscription = onIdle(model, done)
        tick(model, seconds: 130)
        XCTAssertTrue(model.busy)
        await fulfillment(of: [done], timeout: 10)
        subscription.cancel()

        let scanned = await engine.scanned
        let reviewed = await reviewer.reviewed
        let cleaned = await engine.cleaned
        XCTAssertEqual(scanned, [[.packageCache], [.compilerCache]])
        XCTAssertEqual(reviewed, [["old", "keep"]])
        XCTAssertEqual(cleaned, ["old"])
        XCTAssertEqual(model.scanWarnings.count, 1)
        XCTAssertTrue(model.history.contains { $0.title.contains("検索できませんでした") })
        XCTAssertTrue(model.history.contains { $0.title == "AIが見送り · keep" })
        XCTAssertTrue(model.history.contains { $0.title == "掃除済み · old" })
        let restored = CareModel(defaults: defaults, makeEngine: { _ in engine }, reviewer: reviewer)
        XCTAssertEqual(restored.history.map(\.id), model.history.map(\.id))
        for seconds in stride(from: 135, through: 170, by: 5) { tick(restored, seconds: seconds) }
        XCTAssertFalse(restored.busy)
        XCTAssertEqual(restored.history.count, model.history.count)
    }

    func testManualReviewOnlySeesSelection() async {
        let defaults = makeDefaults()
        let engine = FakeEngine([item("picked"), item("untouched")])
        let reviewer = FakeReviewer(approved: ["picked"])
        let model = CareModel(defaults: defaults, makeEngine: { _ in engine }, reviewer: reviewer)
        model.prefs.kinds = [.packageCache]
        model.prefs.provider = .claude
        let scanned = expectation(description: "候補一覧を表示")
        let scanSubscription = onIdle(model, scanned)
        model.runScan()
        await fulfillment(of: [scanned], timeout: 10)
        scanSubscription.cancel()
        let scannedCleaned = await engine.cleaned
        let scannedReviewed = await reviewer.reviewed
        XCTAssertTrue(scannedCleaned.isEmpty)
        XCTAssertTrue(scannedReviewed.isEmpty)
        model.selected = ["picked"]
        let done = expectation(description: "選択した候補の処理が完了")
        let subscription = onIdle(model, done)
        model.reviewSelected()
        await fulfillment(of: [done], timeout: 10)
        subscription.cancel()
        let reviewed = await reviewer.reviewed
        let providers = await reviewer.providers
        let cleaned = await engine.cleaned
        XCTAssertEqual(reviewed, [["picked"]])
        XCTAssertEqual(providers, [.claude])
        XCTAssertEqual(cleaned, ["picked"])
        XCTAssertEqual(model.candidates.map(\.id), ["untouched"])
        XCTAssertEqual(model.cleanupResult, "テストで移動を記録")
        XCTAssertTrue(model.status.contains("掃除 1候補"))
        XCTAssertEqual(CareModel(defaults: defaults).cleanupResult, model.cleanupResult)
    }

    func testUnmetDiskGoalRetriesEmptyScanAndRecordsDecimalShortfall() async {
        let defaults = makeDefaults()
        let engine = FakeEngine([])
        let reviewer = FakeReviewer(approved: [])
        let model = CareModel(defaults: defaults, makeEngine: { _ in engine }, reviewer: reviewer)
        model.prefs.automatic = true
        model.prefs.diskEnabled = true
        model.prefs.diskGoalGB = 200
        model.prefs.kinds = [.compilerCache]
        let lowDisk = ResourceSample(cpuPercent: 5, availableMemoryBytes: 8 << 30, freeDiskBytes: 43_000_000_000)
        var nextTick = 0
        for trigger in [30, 1830] {
            for seconds in stride(from: nextTick, to: trigger, by: 5) {
                tick(model, seconds: seconds, sample: lowDisk)
                XCTAssertFalse(model.busy)
            }
            let done = expectation(description: "空き不足時の検索が完了")
            let subscription = onIdle(model, done)
            tick(model, seconds: trigger, sample: lowDisk)
            await fulfillment(of: [done], timeout: 10)
            subscription.cancel()
            nextTick = trigger + 5
        }
        let scans = await engine.scanned
        XCTAssertEqual(scans, [[.compilerCache], [.compilerCache]])
        let reviewed = await reviewer.reviewed
        XCTAssertTrue(reviewed.isEmpty)
        let completed = model.history.filter { $0.title == "掃除候補はありません" }
        XCTAssertEqual(completed.count, 2)
        for record in completed {
            XCTAssertTrue(record.detail.contains("30日以上"))
            XCTAssertTrue(record.detail.contains("候補は0件"))
            XCTAssertTrue(record.detail.contains("43.0 GB"))
            XCTAssertTrue(record.detail.contains("目標 200.0 GB"))
            XCTAssertTrue(record.detail.contains("あと157.0 GB"))
        }
        XCTAssertEqual(CareModel(defaults: defaults).prefs.disk, 200_000_000_000 / 1_073_741_824.0)
    }

    func testAllSearchesFailWithoutReportingZeroCandidates() async {
        let engine = FakeEngine([], unavailable: .compilerCache)
        let model = CareModel(defaults: makeDefaults(), makeEngine: { _ in engine })
        model.prefs.kinds = [.compilerCache]
        let done = expectation(description: "検索失敗の履歴を記録")
        let subscription = onIdle(model, done)
        model.runScan()
        await fulfillment(of: [done], timeout: 10)
        subscription.cancel()
        XCTAssertTrue(model.history.first?.detail.contains("候補の有無は不明") == true)
        XCTAssertEqual(model.scanWarnings.count, 1)
    }

    func testDisablingAutomationWhileReviewingPreventsCleanup() async {
        let started = expectation(description: "AI審査が開始")
        let done = expectation(description: "中断を記録")
        let engine = FakeEngine([item("selected")])
        let reviewer = FakeReviewer(approved: ["selected"], started: started)
        let model = CareModel(defaults: makeDefaults(), makeEngine: { _ in engine }, reviewer: reviewer)
        let subscription = onIdle(model, done)
        model.prefs.automatic = true
        for seconds in stride(from: 0, through: 30, by: 5) { tick(model, seconds: seconds) }
        await fulfillment(of: [started], timeout: 10)
        model.prefs.automatic = false
        await reviewer.finishReview()
        await fulfillment(of: [done], timeout: 10)
        subscription.cancel()
        let cleaned = await engine.cleaned
        XCTAssertTrue(cleaned.isEmpty)
        XCTAssertTrue(model.history.contains { $0.title == "処理を中断" })
        XCTAssertEqual(model.cleanupResult, "処理を中止しました")
    }

    func testDisabledTriggersDoNotRun() {
        let model = CareModel(defaults: makeDefaults(), makeEngine: { _ in FakeEngine([]) }, reviewer: FakeReviewer(approved: []))
        model.prefs.automatic = true
        model.prefs.cpuEnabled = false
        model.prefs.memoryEnabled = false
        let poor = ResourceSample(cpuPercent: 100, availableMemoryBytes: 0, freeDiskBytes: 0)
        for seconds in stride(from: 0, through: 60, by: 5) { tick(model, seconds: seconds, sample: poor) }
        XCTAssertFalse(model.busy)
        XCTAssertTrue(model.history.isEmpty)
    }

    func testProjectSelectionReachesManualAndAutomaticCleaners() async {
        let defaults = makeDefaults()
        let repo = URL(fileURLWithPath: "/fixture/selected/project")
        let engine = FakeEngine([item("cache", .projectBuildCache), item("tree", .gitWorktree)])
        let reviewer = FakeReviewer(approved: ["cache", "tree"])
        var scopes: [URL?] = []
        let model = CareModel(defaults: defaults, makeEngine: { folder in
            scopes.append(folder)
            return engine
        }, reviewer: reviewer, discoverRepositories: { ([], []) })
        XCTAssertNil(model.prefs.projectFolder)
        XCTAssertTrue(model.prefs.kinds.isDisjoint(with: [.gitWorktree, .projectBuildCache]))
        model.prefs.projectFolder = repo
        model.prefs.kinds = [.gitWorktree, .projectBuildCache]

        let scanned = expectation(description: "手動検索")
        let scanSubscription = onIdle(model, scanned)
        model.runScan()
        await fulfillment(of: [scanned], timeout: 10)
        scanSubscription.cancel()
        let manual = expectation(description: "手動掃除")
        let manualSubscription = onIdle(model, manual)
        model.reviewSelected()
        await fulfillment(of: [manual], timeout: 10)
        manualSubscription.cancel()

        model.prefs.automatic = true
        let automated = expectation(description: "閾値から自動掃除")
        let autoSubscription = onIdle(model, automated)
        for seconds in stride(from: 0, through: 30, by: 5) { tick(model, seconds: seconds) }
        await fulfillment(of: [automated], timeout: 10)
        autoSubscription.cancel()
        XCTAssertEqual(scopes, [repo, repo, repo])
        let cleaned = await engine.cleaned
        XCTAssertEqual(cleaned, ["tree", "cache", "tree", "cache"])
        let restored = CareModel(defaults: defaults)
        XCTAssertEqual(restored.prefs.projectFolder, repo)
        XCTAssertEqual(restored.prefs.kinds, [.gitWorktree, .projectBuildCache])
    }

    func testLoadingOlderPreferencesPreservesChosenSettings() throws {
        var stored = Preferences()
        stored.automatic = true
        stored.memory = 3
        stored.provider = .claude
        stored.kinds = [.dockerBuildCache]
        let encoded = try JSONEncoder().encode(stored)
        var previous = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        for key in ["cpuEnabled", "memoryEnabled", "diskEnabled", "projectFolder"] { previous.removeValue(forKey: key) }
        let defaults = makeDefaults()
        defaults.set(try JSONSerialization.data(withJSONObject: previous), forKey: "preferences.v1")
        let model = CareModel(defaults: defaults, makeEngine: { _ in FakeEngine([]) }, reviewer: FakeReviewer(approved: []))
        XCTAssertEqual(model.prefs, stored)
    }

    func testZeroDayRetentionKeepsTrashedKindsAtOneDayAndHistoryKeepsTwentyEntries() throws {
        var prefs = Preferences()
        prefs.days = 0
        XCTAssertEqual(prefs.age(for: .packageCache), 0)
        XCTAssertEqual(prefs.age(for: .dockerBuildCache), 0)
        XCTAssertEqual(prefs.age(for: .databaseBackup), 1)
        XCTAssertEqual(prefs.age(for: .projectBuildCache), 1)
        XCTAssertEqual(prefs.ageDescription, "経過日数を問わない項目")

        let defaults = makeDefaults()
        let stored = (0..<30).map { HistoryItem(title: "記録 \($0)", detail: "") }
        defaults.set(try JSONEncoder().encode(stored), forKey: "history.v1")
        let model = CareModel(defaults: defaults, makeEngine: { _ in FakeEngine([]) }, reviewer: FakeReviewer(approved: []))
        XCTAssertEqual(model.history.map(\.title), stored.prefix(20).map(\.title))
    }

    func testMultipleRepositoriesRouteEachCleanupAndOnlyScanGlobalCachesOnce() async {
        let defaults = makeDefaults()
        let first = URL(fileURLWithPath: "/fixture/first")
        let second = URL(fileURLWithPath: "/fixture/second")
        let a = FakeEngine([item("tree", .gitWorktree)])
        let b = FakeEngine([item("rust", .rustBuildCache)])
        let global = FakeEngine([item("brew", .packageCache)])
        let model = CareModel(defaults: defaults, makeEngine: {
            $0 == first ? a : $0 == second ? b : global
        }, reviewer: FakeReviewer(approved: ["tree", "rust", "brew"]), discoverRepositories: { ([first, second, first], []) })
        model.prefs.kinds = [.gitWorktree, .rustBuildCache, .packageCache]
        model.prefs.rustDays = 0

        let scan = expectation(description: "両方のリポジトリを検索")
        let subscription = onIdle(model, scan)
        model.runScan()
        await fulfillment(of: [scan], timeout: 10)
        subscription.cancel()
        XCTAssertEqual(model.project(for: item("rust", .rustBuildCache)), second)
        let cleanup = expectation(description: "選んだ項目のリポジトリで処理")
        let completion = onIdle(model, cleanup)
        var cleanupStatus: [String] = []
        let progress = model.$status.sink { cleanupStatus.append($0) }
        model.reviewSelected()
        await fulfillment(of: [cleanup], timeout: 10)
        completion.cancel()
        progress.cancel()
        XCTAssertTrue(cleanupStatus.contains { $0.contains("128 / 256ファイルを処理済み") })
        let globalScans = await global.scanned
        let aCleaned = await a.cleaned, bCleaned = await b.cleaned
        let aAges = await a.cleanAges, bAges = await b.cleanAges
        let bScannedAges = await b.scanAges
        XCTAssertEqual(globalScans, [[.packageCache]])
        XCTAssertEqual(aCleaned, ["tree"])
        XCTAssertEqual(bCleaned, ["rust"])
        XCTAssertEqual(aAges, [30])
        XCTAssertEqual(bAges, [0])
        XCTAssertEqual(bScannedAges.sorted(), [0, 30])
        let restored = CareModel(defaults: defaults).prefs
        XCTAssertTrue(restored.projectFolders.isEmpty)
        XCTAssertEqual(restored.rustDays, 0)
    }
}
