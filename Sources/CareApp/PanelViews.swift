import SwiftUI
import CareCore

struct PanelView: View {
    @ObservedObject var model: CareModel
    @State private var confirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Image(systemName: "waveform.path.ecg").foregroundStyle(.teal)
                Text("Mac Resource Care").font(.headline)
                Spacer()
                Text("CPU \(CareModel.cpuText(model.sample.cpuPercent))   空き \(CareModel.capacity(model.sample.availableMemoryBytes))")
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
            case .jobs: JobPanelView(sample: model.sample)
            case .candidates: candidateView
            }
            Divider()
            HStack(spacing: 8) {
                if model.busy { ProgressView().controlSize(.small) }
                Text(model.status).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).textSelection(.enabled).help(model.status)
                Spacer()
                if model.busy { Button("中止") { model.cancel() }.controlSize(.small) }
            }.padding(.horizontal, 22).padding(.vertical, 11)
        }
        .frame(minWidth: 560, minHeight: 445)
        .alert("選択した\(model.selected.count)件を審査して掃除しますか？", isPresented: $confirm) {
            Button("キャンセル", role: .cancel) {}
            Button("審査して掃除") { model.reviewSelected() }
        } message: {
            Text("\(model.prefs.provider.label)が承認し、実行直前の検査を通過した項目を処理します。キャッシュファイルとダンプはゴミ箱に移動します。Dockerの対象とGitワークツリーは削除します。")
        }
    }

    private var candidateView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("掃除候補").font(.title2.bold())
                Spacer()
                Button("候補を検索") { model.runScan() }.disabled(model.busy || model.prefs.kinds.isEmpty)
            }
            Text("対象期間は\(model.prefs.days)日以上。一度に最大\(ReviewedCleanup.limit)件を審査できます。")
                .font(.callout).foregroundStyle(.secondary)
            if !model.scanWarnings.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(model.scanWarnings, id: \.self) { line in
                        Label(line, systemImage: "exclamationmark.circle").font(.caption).textSelection(.enabled)
                    }
                }.foregroundStyle(.orange)
            }
            if model.candidates.isEmpty {
                Spacer()
                VStack(spacing: 10) {
                    Image(systemName: model.scanned ? "checkmark.circle" : "magnifyingglass").font(.largeTitle).foregroundStyle(.teal)
                    Text(model.busy ? "処理中です" : model.scanned ? "表示する候補はありません" : "掃除候補を検索できます")
                    if !model.scanned {
                        Text("検索すると、対象と容量をここで確認できます。")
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
                            Text(item.kind.label).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(item.bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "容量不明")
                            .font(.callout).foregroundStyle(.secondary)
                    }.padding(.vertical, 3)
                }.listStyle(.inset)
                HStack {
                    Text("\(model.selected.count)件を選択").foregroundStyle(.secondary)
                    Spacer()
                    Button("AIで審査して掃除…") { confirm = true }
                        .buttonStyle(.borderedProminent).tint(.teal).disabled(model.selected.isEmpty || model.busy)
                }
            }
        }.padding(.horizontal, 22).padding(.bottom, 16)
    }

    @ViewBuilder private var historyView: some View {
        if model.history.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "clock").font(.largeTitle).foregroundStyle(.secondary)
                Text("掃除の履歴はまだありません")
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(model.history) { event in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .top) {
                        Text(event.title).fontWeight(.medium)
                        Spacer()
                        Text(event.date.formatted(date: .abbreviated, time: .standard)).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(event.detail).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }.padding(.vertical, 4)
            }.listStyle(.inset)
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: CareModel

    var body: some View {
        Form {
            Section {
                Toggle("閾値に達したら自動で掃除", isOn: $model.prefs.automatic)
                Picker("AIによる審査", selection: $model.prefs.provider) {
                    ForEach(AIProvider.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Text("選んだCLIにサブスクリプションのアカウントでログインしてください。AIには候補の種類・容量などを送り、審査に失敗した場合は掃除を中止します。")
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text("自動掃除") }

            Section {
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
                HStack {
                    Toggle("空きディスク", isOn: $model.prefs.diskEnabled).toggleStyle(.checkbox)
                    Spacer()
                    Stepper("\(Int(model.prefs.disk)) GiB 以下", value: $model.prefs.disk, in: 1...1024, step: 1)
                        .disabled(!model.prefs.diskEnabled)
                }
                Text("いずれかの条件が30秒続くと開始します。次の自動掃除は正常値に戻った後、前回から30分以上経過してからです。ファイルの掃除はディスクが対象で、RAMの解放や高負荷プロセスの終了は行いません。")
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text("開始条件") }

            Section {
                Stepper("\(model.prefs.days)日以上経過した項目", value: $model.prefs.days, in: 7...365)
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
                if !model.prefs.kinds.isDisjoint(with: [.gitWorktree, .projectBuildCache]) {
                    FolderSelection(label: "主リポジトリ", folder: $model.prefs.projectFolder)
                    Text("主リポジトリのフォルダを選びます。古く、変更のない作業コピーが対象です。ブランチ付きは codex/・claude/ で始まり、主リポジトリで開いているブランチに統合済みの場合に限ります。削除後もブランチを保持します。ビルドキャッシュはSwiftPMのオブジェクトファイルとCargoの型情報キャッシュを調べます。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("ファイルはゴミ箱から戻せます。ディスク容量を回収するにはFinderで該当項目を削除してください。Dockerは元のDockerfile・ビルド元ファイル・依存先を使って再ビルドできる場合に有効にしてください。DBは指定フォルダに内容が一致するダンプを1部以上残します。")
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text("掃除の対象") }
        }
        .formStyle(.grouped)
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
