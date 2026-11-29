import SwiftUI
import CareCore

struct ActivityTrace: View {
    let values: [Double?]
    let ceiling: Double
    let color: Color

    var body: some View {
        Canvas { context, size in
            var baseline = Path()
            baseline.move(to: CGPoint(x: 0, y: size.height - 1))
            baseline.addLine(to: CGPoint(x: size.width, y: size.height - 1))
            context.stroke(baseline, with: .color(color.opacity(0.22)), lineWidth: 1)
            var line = Path()
            var inSegment = false
            for (idx, value) in values.enumerated() {
                guard let value else { inSegment = false; continue }
                let x = size.width * CGFloat(36 - values.count + idx) / 35
                let y = (size.height - 3) * (1 - min(max(value / ceiling, 0), 1)) + 1
                let point = CGPoint(x: x, y: y)
                if inSegment { line.addLine(to: point) } else { line.move(to: point) }
                inSegment = true
            }
            context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
        }
        .accessibilityHidden(true)
    }
}

struct MetricCard: View {
    let title: String
    let reading: String
    let symbol: String
    let tint: Color
    let values: [Double?]
    let ceiling: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol)
                .font(.callout).foregroundStyle(.secondary)
            Text(reading)
                .font(.system(size: 23, weight: .semibold, design: .rounded))
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.74)
            ActivityTrace(values: values, ceiling: ceiling, color: tint).frame(height: 20)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(tint.opacity(0.17), lineWidth: 1))
    }
}

struct DiskCapacitySummary: View {
    let freeBytes: UInt64?
    let goalGB: Double?

    private var remaining: String {
        guard let freeBytes, let goalGB else { return "計測できません" }
        let shortfall = goalGB - Double(freeBytes) / 1_000_000_000
        if shortfall <= 0 { return "達成" }
        if shortfall < 0.1 { return "0.1 GB未満" }
        return shortfall.formatted(.number.precision(.fractionLength(1))) + " GB"
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 16) {
                readings
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 8) { readings }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder private var readings: some View {
        reading("空きディスク", value: freeBytes.map { CareModel.diskCapacity($0) } ?? "計測できません")
        if let goalGB {
            reading("目標", value: goalGB.formatted(.number.precision(.fractionLength(0...1))) + " GB")
            reading("目標まで", value: remaining)
        }
    }

    private func reading(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.weight(.semibold).monospacedDigit())
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .combine)
    }
}

struct MonitorView: View {
    @ObservedObject var model: CareModel
    let openPanel: (PanelTab) -> Void
    let quit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 9) {
                Image(systemName: "waveform.path.ecg.rectangle.fill")
                    .font(.title2).foregroundStyle(.teal)
                Text("Mac Resource Care").font(.headline)
                Spacer()
                Button { openPanel(.settings) } label: { Image(systemName: "gearshape") }
                    .buttonStyle(.borderless).help("設定").accessibilityLabel("設定")
            }
            HStack(spacing: 8) {
                MetricCard(title: "CPU使用率", reading: CareModel.cpuText(model.sample.cpuPercent),
                           symbol: "cpu", tint: .teal, values: model.samples.map(\.cpuPercent), ceiling: 100)
                MetricCard(title: "空きメモリ", reading: CareModel.capacity(model.sample.availableMemoryBytes),
                           symbol: "memorychip", tint: .indigo,
                           values: model.samples.map { $0.availableMemoryBytes.map(Double.init) },
                           ceiling: Double(ProcessInfo.processInfo.physicalMemory))
            }
            DiskCapacitySummary(freeBytes: model.sample.freeDiskBytes,
                                goalGB: model.prefs.diskEnabled ? model.prefs.diskGoalGB : nil)
            Divider()
            HStack {
                Label(model.prefs.automatic ? "自動掃除オン" : "自動掃除オフ",
                      systemImage: model.prefs.automatic ? "circle.fill" : "circle")
                    .foregroundStyle(model.prefs.automatic ? Color.teal : Color.secondary)
                Spacer()
                Button("掃除の履歴") { openPanel(.history) }.buttonStyle(.link)
            }
            if model.busy {
                Text(model.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            if model.isCPUPinned {
                Button("CPUを使うアプリを確認…") { openPanel(.settings) }
                    .buttonStyle(.link)
            }
            HStack {
                Button("掃除画面を開く") { openPanel(.candidates) }
                    .buttonStyle(.borderedProminent).tint(.teal)
                Spacer()
                Button("終了", action: quit).buttonStyle(.borderless).foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .frame(width: 348)
    }
}
