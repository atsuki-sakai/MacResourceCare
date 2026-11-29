import CareCore
import SwiftUI

struct JobPanelView: View {
    let advice: WorkloadAdvice

    var body: some View {
        Form {
            Section {
                Label(advice.title, systemImage: symbol).font(.headline)
                Text(advice.reason).foregroundStyle(.secondary)
                LabeledContent("Mac全体のCPU使用率（直近3回の平均）",
                               value: advice.averageCPU.map { String(format: "%.0f%%", $0) } ?? "計測中")
                LabeledContent("メモリプレッシャー", value: advice.memoryPressure.rawValue)
            } header: { Text("新しいチャットへの依頼") }

            Section {
                if let processes = advice.processes {
                    if processes.isEmpty {
                        Text("CPUを5%以上使っている対象プロセスはありません。").foregroundStyle(.secondary)
                    } else {
                        ForEach(processes) { group in
                            LabeledContent(group.name, value: "\(group.count)プロセス")
                        }
                    }
                } else {
                    Text("プロセスの内訳は未取得です。").foregroundStyle(.secondary)
                }
            } header: { Text("CPUを使用している開発ツール") } footer: {
                Text("現在のユーザーがデスクトップやターミナルから起動したツールのうち、CPUを1コアの5%以上使うプロセスを集計します。1つのチャットから複数のプロセスが起動する場合があります。")
            }
        }
        .formStyle(.grouped)
    }

    private var symbol: String {
        switch advice.state {
        case .measuring: return "clock"
        case .ready: return "checkmark.circle"
        case .wait: return "pause.circle"
        }
    }
}
