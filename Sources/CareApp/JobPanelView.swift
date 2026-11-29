import CareCore
import SwiftUI

@MainActor
final class JobPanelModel: ObservableObject {
    @Published private(set) var configuration = JobGateConfiguration()
    @Published private(set) var running: [JobGateEntry] = []
    @Published private(set) var waiting: [JobGateEntry] = []
    @Published private(set) var loaded = false
    @Published private(set) var saving = false
    @Published private(set) var hooksInstalled: Bool?
    @Published private(set) var updatingHooks = false
    @Published private(set) var hookError: String?
    @Published private(set) var readError: String?
    @Published var actionMessage: String?

    private let gate: JobGate
    private var revision = 0

    init(gate: JobGate = JobGate()) { self.gate = gate }

    func refresh() async {
        guard !saving else { return }
        let before = revision
        do {
            let snapshot = try await Task.detached(priority: .utility) { [gate] in try gate.snapshot() }.value
            guard !Task.isCancelled, revision == before else { return }
            configuration = snapshot.configuration
            running = snapshot.running
            waiting = snapshot.waiting
            loaded = true
            readError = nil
        } catch {
            guard revision == before else { return }
            loaded = false
            readError = error.localizedDescription
        }
    }

    func binding<T>(_ key: WritableKeyPath<JobGateConfiguration, T>) -> Binding<T> {
        Binding(get: { self.configuration[keyPath: key] }, set: { newValue in
            guard self.loaded, !self.saving else { return }
            var copy = self.configuration
            copy[keyPath: key] = newValue
            self.save(copy)
        })
    }

    private func save(_ copy: JobGateConfiguration) {
        revision += 1
        saving = true
        actionMessage = nil
        Task {
            do { try await Task.detached(priority: .utility) { [gate] in try gate.configure(copy) }.value }
            catch { actionMessage = "設定を保存できませんでした。\(error.localizedDescription)" }
            saving = false
            await refresh()
        }
    }

    func updateHooks(_ enabled: Bool? = nil) async {
        guard !updatingHooks else { return }
        updatingHooks = true
        defer { updatingHooks = false }
        let helpers = TerminalJob.helpers
        do {
            hooksInstalled = try await Task.detached(priority: .utility) {
                let integration = CodexHookIntegration(helpers: helpers)
                if let enabled { try integration.setEnabled(enabled) }
                return try integration.isInstalled()
            }.value
            hookError = nil
        } catch {
            hooksInstalled = nil
            hookError = error.localizedDescription
        }
    }
}

struct JobPanelView: View {
    let sample: ResourceSample
    @StateObject private var model = JobPanelModel()
    @AppStorage("jobWorkingDirectory") private var workingPath = ""
    @State private var opening = false
    @State private var shortcutMessage: String?

    private var folder: Binding<URL?> {
        Binding(get: { workingPath.isEmpty ? nil : URL(fileURLWithPath: workingPath, isDirectory: true) },
                set: { workingPath = $0?.path ?? "" })
    }

    var body: some View {
        Form {
            Section {
                FolderSelection(label: "作業フォルダ", folder: folder)
                HStack {
                    ForEach([AIProvider.codex, .claude], id: \.self) { provider in
                        Button("\(provider.label)を開く") { open(provider) }
                    }
                }
                .disabled(workingPath.isEmpty || opening)
                Text("選んだフォルダでターミナルを開き、順番が来たらCLIを起動します。ここから起動したCLIは終了まで1枠を使います。")
                    .font(.caption).foregroundStyle(.secondary)
                if let message = model.actionMessage { Text(message).font(.caption).textSelection(.enabled) }
            } header: { Text("ジョブを開始") }

            Section {
                Toggle("Codexデスクトップのチャットも制限", isOn: Binding(
                    get: { model.hooksInstalled == true },
                    set: { enabled in Task { await model.updateHooks(enabled) } }
                )).disabled(model.updatingHooks || model.hooksInstalled == nil)
                Text("オンにすると、Codexのフック設定にMac Resource Careを追加します。Codexの「設定 → Hooks（フック）」またはCLIの /hooks でフックを信頼すると、新しいターンに制限が適用されます。ターミナルから起動したCodexにも適用されます。")
                    .font(.caption).foregroundStyle(.secondary)
                if let error = model.hookError {
                    Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                    Button("状態を再確認") { Task { await model.updateHooks() } }
                }
                CodexAgentLimitView()
            } header: { Text("Codexとの連携") }

            Section {
                if let error = model.readError {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                } else if !model.loaded {
                    ProgressView().controlSize(.small)
                } else {
                    HStack {
                        Label("実行中 \(model.running.count) 件", systemImage: "play.circle")
                        Spacer()
                        Label("待機中 \(model.waiting.count) 件", systemImage: "clock")
                    }
                    ForEach(model.running) { entry in
                        LabeledContent(entry.command, value: "実行中 · PID \(entry.pid)")
                    }
                    ForEach(Array(model.waiting.enumerated()), id: \.element.id) { index, entry in
                        LabeledContent(entry.command, value: "順番 \(index + 1) · PID \(entry.pid)")
                    }
                    if !model.waiting.isEmpty {
                        Text(waitReason).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: { Text("実行キュー") }

            Section {
                Stepper("同時実行の上限　\(model.configuration.maxConcurrent) 件",
                        value: model.binding(\.maxConcurrent), in: 1...32)
                Stepper(model.configuration.cpuCeiling == 100 ? "CPUの開始条件　制限なし" : "CPUの開始条件　\(Int(model.configuration.cpuCeiling))%未満",
                        value: model.binding(\.cpuCeiling), in: 1...100)
                Stepper(model.configuration.memoryFloorGiB == 0 ? "空きメモリの開始条件　制限なし" : "空きメモリの開始条件　\(model.configuration.memoryFloorGiB.formatted()) GiB以上",
                        value: model.binding(\.memoryFloorGiB), in: 0...128, step: 0.25)
            } header: { Text("新しいジョブの開始条件") }.disabled(!model.loaded || model.saving)

            Section {
                Text("ターミナルから使うときは、コマンドの先頭にcare-runを付けます。上限は同じユーザーの全ターミナルで共通です。")
                Button("~/.local/bin にcare-runを追加") {
                    do {
                        _ = try TerminalJob.installShortcut()
                        shortcutMessage = "準備できました。~/.local/bin がPATHに含まれていれば「care-run swift build」のように起動できます。"
                    } catch { shortcutMessage = error.localizedDescription }
                }
                if let shortcutMessage { Text(shortcutMessage).font(.caption).textSelection(.enabled) }
                Text(TerminalJob.shellWord(TerminalJob.runner.path) + " swift build")
                    .font(.caption.monospaced()).textSelection(.enabled)
                Button("実行例をコピー") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(TerminalJob.shellWord(TerminalJob.runner.path) + " swift build", forType: .string)
                }
            } header: { Text("ほかのコマンドも制限する") }
        }
        .formStyle(.grouped)
        .task { await model.updateHooks() }
        .task {
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private var waitReason: String {
        let config = model.configuration
        if model.running.count >= config.maxConcurrent { return "実行中のジョブが終了すると、次のジョブを開始できます。" }
        if config.cpuCeiling < 100, let cpu = sample.cpuPercent, cpu >= config.cpuCeiling { return "CPU使用率が下がるまで待機しています。" }
        if let memory = sample.availableMemoryBytes, Double(memory) / 1_073_741_824 < config.memoryFloorGiB { return "空きメモリが増えるまで待機しています。" }
        return "開始条件を確認しています。"
    }

    private func open(_ provider: AIProvider) {
        guard let directory = folder.wrappedValue, !opening else { return }
        opening = true
        model.actionMessage = nil
        Task {
            defer { opening = false }
            do { try await TerminalJob.open(provider, workingDirectory: directory) }
            catch { model.actionMessage = error.localizedDescription }
        }
    }
}

private struct CodexAgentLimitView: View {
    @State private var snapshot: CodexAgentLimitSnapshot?
    @State private var desired = "2"
    @State private var busy = false
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("1チャットのサブエージェント上限")
            HStack {
                Text(snapshot.map { $0.value.map { "現在 \($0)件" } ?? "現在はCodexの既定値" } ?? "現在値は未確認")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                TextField("件数", text: $desired).frame(width: 54)
                    .accessibilityLabel("新しいサブエージェント上限")
                Button("適用") { Task { await update(write: true) } }
                    .disabled(busy || snapshot == nil || (Int(desired) ?? 0) < 1 || Int(desired) == snapshot?.value)
                Button("再取得") { Task { await update(write: false) } }.disabled(busy)
            }
            Text("Codexのユーザー設定に保存します。変更後は新しいチャットを開始してください。反映されない場合はCodexを再起動してください。")
                .font(.caption).foregroundStyle(.secondary)
            if let issue { Text(issue).font(.caption).foregroundStyle(.orange).textSelection(.enabled) }
        }
        .task { if snapshot == nil { await update(write: false) } }
    }

    @MainActor private func update(write: Bool) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let previous = snapshot, value = Int(desired)
        do {
            let current = try await Task.detached(priority: .utility) {
                let client = CodexAgentLimit()
                if write, let previous, let value { return try client.apply(value, replacing: previous) }
                return try client.read()
            }.value
            snapshot = current
            if let value = current.value { desired = String(value) }
            issue = nil
        } catch {
            snapshot = nil
            issue = error.localizedDescription
        }
    }
}
