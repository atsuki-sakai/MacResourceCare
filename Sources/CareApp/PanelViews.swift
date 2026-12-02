import CareCore
import ServiceManagement
import SwiftUI

struct PanelView: View {
    @ObservedObject var model: CareModel
    @State private var confirm = false
    @State private var cleanupToGoal = false
    @State private var showWarnings = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: "waveform.path.ecg").foregroundStyle(.teal)
                Text("Mac Resource Care").font(.headline)
                Spacer()
                Text("CPU \(CareModel.cpuText(model.sample.cpuPercent))   空きメモリ \(CareModel.capacity(model.sample.availableMemoryBytes))")
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 22).padding(.vertical, 13)
            Divider()
            Picker("表示", selection: $model.tab) {
                ForEach(PanelTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().pickerStyle(.segmented).padding(.horizontal, 22).padding(.vertical, 14)
            switch model.tab {
            case .settings: SettingsView(model: model)
            case .history: historyView
            case .candidates: candidateView
            }
            if model.busy {
                Divider()
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(model.status).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2).textSelection(.enabled).help(model.status)
                    Spacer()
                    Button("中止") { model.cancel() }.controlSize(.small)
                }.padding(.horizontal, 22).padding(.vertical, 11)
            }
        }
        .frame(minWidth: 560, minHeight: 445)
    }

    private var candidateView: some View {
        VStack(alignment: .leading, spacing: 12) {
            DiskCapacitySummary(freeBytes: model.sample.freeDiskBytes,
                                goalGB: model.prefs.diskEnabled ? model.prefs.diskGoalGB : nil)
            cleanupActions
            if !model.busy, let result = model.cleanupResult {
                VStack(alignment: .leading, spacing: 4) {
                    Text("直近の掃除").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(result)
                        .font(.callout)
                        .lineLimit(3)
                        .textSelection(.enabled)
                        .help(result)
                }
            }
            if !model.scanWarnings.isEmpty {
                DisclosureGroup(isExpanded: $showWarnings) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(model.scanWarnings, id: \.self) { line in
                                Text(line).font(.caption).textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                    }
                    .frame(maxHeight: 96)
                } label: {
                    Label("検索時の注意 \(model.scanWarnings.count)件", systemImage: "exclamationmark.circle")
                        .font(.callout)
                }
            }
            if model.candidates.isEmpty {
                Spacer()
                VStack(spacing: 10) {
                    Image(systemName: !model.scanWarnings.isEmpty ? "exclamationmark.circle" : model.scanned ? "checkmark.circle" : "magnifyingglass")
                        .font(.largeTitle).foregroundStyle(.secondary)
                    Text(model.busy ? "処理中です" : model.scanned ? model.status : "掃除候補を検索できます")
                    if !model.busy, !model.scanned {
                        Text("候補を検索すると、対象と容量をここで確認できます。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity)
                Spacer()
            } else {
                List(model.candidates) { item in
                    HStack {
                        Toggle(isOn: Binding(get: { model.selected.contains(item.id) }, set: { value in
                            if value { model.selected.insert(item.id) } else { model.selected.remove(item.id) }
                        })) { EmptyView() }.labelsHidden().toggleStyle(.checkbox)
                        .accessibilityLabel(item.title)
                        .disabled(model.busy || (!model.selected.contains(item.id) && model.selected.count >= ReviewedCleanup.limit))
                        Image(systemName: item.kind.icon).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).lineLimit(1).truncationMode(.middle).help(item.title)
                            Text([model.project(for: item)?.lastPathComponent, item.kind.label].compactMap { $0 }.joined(separator: " ／ "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(item.bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "容量不明")
                            .font(.callout).foregroundStyle(.secondary)
                    }.padding(.vertical, 3)
                }.listStyle(.inset)
                HStack {
                    Text("\(model.selected.count)件を選択 · 一度に最大\(ReviewedCleanup.limit)件")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("AIで審査して掃除…") {
                        cleanupToGoal = false
                        confirm = true
                    }
                    .buttonStyle(.borderedProminent).tint(.teal).disabled(model.selected.isEmpty || model.busy)
                }
            }
        }
        .padding(.horizontal, 22).padding(.bottom, 16)
        .alert(cleanupToGoal ? "目標に向けて今すぐ掃除しますか？" : "選択した\(model.selected.count)件を審査して掃除しますか？",
               isPresented: $confirm) {
            Button("キャンセル", role: .cancel) {}
            if cleanupToGoal {
                Button("AIで審査して掃除を開始", role: .destructive) { model.runGoalCleanup() }
            } else {
                Button("審査して掃除") { model.reviewSelected() }
            }
        } message: {
            if cleanupToGoal {
                Text("設定で選んだ対象を検索し、\(model.prefs.provider.label)の承認と安全検査を通ったものを直接削除します。再生成できるキャッシュは新しいものも調べます。Gitワークツリーは、PRがあってpush済みなら更新直後でも、それ以外は最後の更新から3時間以上たったものが対象です。終了したセッションのClaude Code・Codexの一時ファイルも対象です。DBダンプは対象外です。空き容量が目標に達するか、候補を処理し終えると止まります。")
            } else {
                Text("\(model.prefs.provider.label)が承認し、実行直前の検査を通過した項目を処理します。Rust生成物・Dockerの対象・Gitワークツリーは直接削除します。他のキャッシュファイルとダンプはゴミ箱に移動します。")
            }
        }
    }

    private var cleanupActions: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    candidateHeading
                    Spacer(minLength: 0)
                    cleanupButtons
                }
                VStack(alignment: .leading, spacing: 8) {
                    candidateHeading
                    cleanupButtons
                }
            }
            if !model.prefs.diskEnabled {
                Button("空き容量の目標を設定") { model.tab = .settings }
                    .buttonStyle(.link)
            } else if let freeBytes = model.sample.freeDiskBytes,
                      Double(freeBytes) / 1_000_000_000 >= model.prefs.diskGoalGB {
                Label("空き容量の目標を達成しています", systemImage: "checkmark.circle")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var candidateHeading: some View {
        Text(model.scanned ? "掃除候補 \(model.candidates.count)件" : "掃除候補")
            .font(.headline)
            .fixedSize()
    }

    private var cleanupButtons: some View {
        HStack(spacing: 8) {
            Button("候補を検索") { model.runScan() }
                .disabled(model.busy || model.prefs.kinds.isEmpty)
            if model.prefs.diskEnabled {
                Button("目標まで今すぐ掃除…") {
                    cleanupToGoal = true
                    confirm = true
                }
                .buttonStyle(.borderedProminent).tint(.teal)
                .disabled(!model.canRunGoalCleanup)
            }
        }
        .fixedSize()
    }

    private var historyView: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text("掃除の履歴").font(.headline)
                Text("掃除の結果や、見送り・失敗の理由を確認できます。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 22)
            if model.history.isEmpty {
                Text("まだ記録はありません")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(model.history) { event in
                    DisclosureGroup {
                        Text(event.detail)
                            .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                            .padding(.top, 4)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(event.title).fontWeight(.medium)
                            Text(event.date.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }.listStyle(.inset)
            }
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: CareModel

    var body: some View {
        Form {
            Section {
                LaunchAtLoginToggle()
            } header: { Text("起動") }

            Section {
                DiskCapacitySummary(freeBytes: model.sample.freeDiskBytes,
                                    goalGB: model.prefs.diskEnabled ? model.prefs.diskGoalGB : nil)
                DiskGoalField(enabled: $model.prefs.diskEnabled, goal: $model.prefs.diskGoalGB)
            } header: { Text("空きディスクの目標") }

            Section {
                Toggle("条件を満たしたら自動で掃除", isOn: $model.prefs.automatic)
                Text("空き容量が目標を下回る間は、30分おきに候補を検索します。")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("AIによる審査", selection: $model.prefs.provider) {
                    ForEach(AIProvider.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Text("選んだCLIにサブスクリプションのアカウントでログインしてください。AIには候補の種類・容量などを送り、審査に失敗した場合は掃除を中止します。")
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text("自動掃除") }

            Section {
                DisclosureGroup("CPU・メモリの開始条件") {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Toggle("CPU使用率", isOn: $model.prefs.cpuEnabled).toggleStyle(.checkbox)
                            Spacer()
                            Stepper("\(Int(model.prefs.cpu))% 以上", value: $model.prefs.cpu, in: 5...100, step: 5)
                                .disabled(!model.prefs.cpuEnabled)
                        }
                        HStack {
                            Toggle("空きメモリ", isOn: $model.prefs.memoryEnabled).toggleStyle(.checkbox)
                            Spacer()
                            Stepper("\(model.prefs.memory.formatted()) GiB 以下", value: $model.prefs.memory, in: 0.25...128, step: 0.25)
                                .disabled(!model.prefs.memoryEnabled)
                        }
                        Text("条件が30秒続くと検索します。CPU・メモリをきっかけとする再検索は、有効な指標が正常に戻り、前回から30分経過した後です。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.top, 10)
                }
            } header: { Text("追加の開始条件") }

            Section {
                BackgroundCPUView(model: model)
            } header: { Text("負荷の高いバックグラウンドアプリ") }

            Section {
                Stepper(model.prefs.days == 0 ? "経過日数を問わずすぐ掃除" : "\(model.prefs.days)日以上経過した項目",
                        value: $model.prefs.days, in: 0...365)
                Text("通常の検索と自動掃除の保管期間です。0日にすると、使用中でなければ作られた直後の項目も掃除します。DBダンプとプロジェクトのビルドキャッシュは1日以上たったものを調べます。")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(CleanupKind.allCases, id: \.self) { kind in
                    Toggle(isOn: Binding(get: { model.prefs.kinds.contains(kind) }, set: { flag in
                        if flag { model.prefs.kinds.insert(kind) } else { model.prefs.kinds.remove(kind) }
                    })) { Label(kind.label, systemImage: kind.icon) }
                }
                if model.prefs.kinds.contains(.dockerImage) {
                    Text("Docker Hubで取得できる公式イメージのダイジェストを照合し、停止中を含む全コンテナが使用しているイメージを保持します。削除したイメージの復元コマンドは履歴に記録します。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if model.prefs.kinds.contains(.databaseBackup) {
                    FolderSelection(label: "ダンプ保管フォルダ", folder: $model.prefs.backupFolder)
                }
                if model.prefs.kinds.contains(where: { $0.usesRepository }) {
                    Label("このMacのローカルGitリポジトリを自動で検索", systemImage: "internaldrive")
                        .font(.callout)
                }
                if model.prefs.kinds.contains(.rustBuildCache) {
                    Stepper("Rust生成物の保管期間  \(model.prefs.age(for: .rustBuildCache))日",
                            value: Binding(get: { model.prefs.age(for: .rustBuildCache) }, set: { model.prefs.rustDays = $0 }),
                            in: 0...365)
                    Text("主リポジトリと登録済みワークツリーのCargoビルド生成物を検索します。0日にすると、使用を終えた生成物も対象になります。削除した生成物は次のビルドで作り直します。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if model.prefs.kinds.contains(.gitWorktree) || model.prefs.kinds.contains(.mergedWorktree) {
                    Text("変更がすべてコミット済みで、使用中でない作業コピーを削除します。push済みでGitHubにPR（状態は問わない）があるブランチは、更新した直後でも対象です。主リポジトリのブランチに統合済みのものは保管期間を過ぎてから対象にします。PRの確認にはログイン済みのGitHub CLI（gh）を使います。.env など無視している設定ファイルは「~/Library/Application Support/MacResourceCare/worktree-backups」に退避し、target や node_modules などの作り直せる生成物は削除します。ブランチは保持します。「不要なGitワークツリー」は codex/・claude/ で始まるブランチ、「他のブランチ」はそれ以外が対象です。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if model.prefs.kinds.contains(.aiTemporaryFiles) {
                    Text("終了したClaude Codeのセッションの一時フォルダと、どのプロセスも使っていないCodexの一時ファイルを削除します。動いているセッションのファイルと、10分以内に書き込まれたファイルは残します。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("ファイルはゴミ箱から戻せます。ディスク容量を回収するにはFinderで該当項目を削除してください。Dockerは元のDockerfile・ビルド元ファイル・依存先を使って再ビルドできる場合に有効にしてください。DBは指定フォルダに内容が一致するダンプを1部以上残します。")
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text("掃除の対象") }
        }
        .formStyle(.grouped)
    }
}

private struct LaunchAtLoginToggle: View {
    @State private var enabled = SMAppService.mainApp.status == .enabled
    @State private var needsApproval = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Macへのログイン時に起動", isOn: Binding(get: { enabled }, set: { update($0) }))
            if needsApproval {
                HStack {
                    Text("システム設定の「ログイン項目」で許可すると有効になります。")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("システム設定を開く") { SMAppService.openSystemSettingsLoginItems() }
                        .buttonStyle(.link).font(.caption)
                }
            }
            if let failure { Text(failure).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
        }
        .onAppear(perform: refresh)
    }

    private func update(_ on: Bool) {
        failure = nil
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            failure = "設定を変更できませんでした。\(error.localizedDescription)"
        }
        refresh()
    }

    private func refresh() {
        let status = SMAppService.mainApp.status
        enabled = status == .enabled || status == .requiresApproval
        needsApproval = status == .requiresApproval
    }
}

private struct DiskGoalField: View {
    @Binding var enabled: Bool
    @Binding var goal: Double
    @State private var draft: String?

    private let style = FloatingPointFormatStyle<Double>.number.grouping(.never).precision(.fractionLength(0...1))

    private var enteredGoal: Double? {
        guard let draft else { return nil }
        let input = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: Locale.current.decimalSeparator ?? ".", with: ".")
        guard let value = Double(input),
              value >= 1, value <= Double(UInt64.max) / 1_000_000_000 else { return nil }
        return value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("空き容量を自動掃除の条件にする", isOn: $enabled).toggleStyle(.checkbox)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    amountField
                    applyButton
                }
                VStack(alignment: .leading, spacing: 8) {
                    amountField
                    applyButton
                }
            }
            .disabled(!enabled)
            if enabled, draft != nil, enteredGoal == nil {
                Text("1 GB以上の数値を入力してください。").font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var amountField: some View {
        HStack(spacing: 6) {
            TextField("目標", text: Binding(get: { draft ?? goal.formatted(style) }, set: { draft = $0 }))
                .accessibilityLabel("目標の空き容量（GB）")
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .frame(minWidth: 84, idealWidth: 112, maxWidth: 140)
                .onSubmit { applyGoal() }
            Text("GB").fixedSize()
        }
    }

    private var applyButton: some View {
        Button("目標を適用") { applyGoal() }.disabled(enteredGoal == nil)
    }

    private func applyGoal() {
        guard enabled, let enteredGoal else { return }
        goal = enteredGoal
        draft = nil
    }
}

struct FolderSelection: View {
    let label: String
    @Binding var folder: URL?

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                Text(folder?.path ?? "未選択")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
            }
            Spacer()
            Button("選択…") { chooseFolder() }.accessibilityLabel(label + "を選択")
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = folder
        panel.prompt = "選択"
        if panel.runModal() == .OK, let url = panel.url { folder = url }
    }
}
