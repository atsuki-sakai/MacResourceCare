import AppKit
import Darwin
import SwiftUI

private struct BackgroundApp: Identifiable, Sendable {
    let id: pid_t
    let bundleIdentifier: String
    let launchDate: Date
    let name: String

    @MainActor
    init?(_ application: NSRunningApplication, protectedPID: pid_t?) {
        let pid = application.processIdentifier
        guard pid > 1, pid != getpid(), pid != protectedPID,
              !application.isTerminated, !application.isActive,
              application.activationPolicy != .prohibited,
              let identifier = application.bundleIdentifier,
              !identifier.lowercased().hasPrefix("com.apple."),
              let launchDate = application.launchDate,
              let bundle = application.bundleURL?.resolvingSymlinksInPath().standardizedFileURL,
              bundle.pathExtension.lowercased() == "app" else { return nil }

        let personalApps = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true).path
        guard let root = ["/Applications", personalApps].first(where: { bundle.path.hasPrefix($0 + "/") })
        else { return nil }
        // Exclude helpers embedded inside another application bundle.
        let parentParts = bundle.path.dropFirst(root.count + 1).split(separator: "/").dropLast()
        guard !parentParts.contains(where: { $0.lowercased().hasSuffix(".app") }) else { return nil }

        self.id = pid
        self.bundleIdentifier = identifier
        self.launchDate = launchDate
        self.name = application.localizedName ?? bundle.deletingPathExtension().lastPathComponent
    }
}

private struct ProcessCPUSample {
    let processStartSeconds: UInt64
    let processStartMicroseconds: UInt64
    let cpuTicks: Double
    let timestamp: UInt64

    static func read(_ pid: pid_t) -> Self? {
        var info = proc_bsdinfo()
        let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, infoSize) == infoSize,
              info.pbi_uid == geteuid(), info.pbi_ruid == getuid() else { return nil }
        var usage = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        guard result == 0 else { return nil }
        return Self(
            processStartSeconds: info.pbi_start_tvsec,
            processStartMicroseconds: info.pbi_start_tvusec,
            cpuTicks: Double(usage.ri_user_time) + Double(usage.ri_system_time),
            timestamp: mach_absolute_time()
        )
    }

    func percent(since previous: Self) -> Double? {
        guard processStartSeconds == previous.processStartSeconds,
              processStartMicroseconds == previous.processStartMicroseconds,
              timestamp > previous.timestamp, cpuTicks >= previous.cpuTicks else { return nil }
        // Darwin reports process CPU time and mach_absolute_time() in the same tick units.
        return (cpuTicks - previous.cpuTicks) / Double(timestamp - previous.timestamp) * 100
    }

    static func measure(_ pids: [pid_t]) async -> [pid_t: Double] {
        await Task.detached(priority: .utility) {
            let initial = pids.compactMap { pid in Self.read(pid).map { (pid, $0) } }
            guard !initial.isEmpty else { return [:] }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            return Dictionary(uniqueKeysWithValues: initial.compactMap { pid, sample in
                Self.read(pid)?.percent(since: sample).map { (pid, $0) }
            })
        }.value
    }
}

struct BackgroundCPUView: View {
    private struct Measurement: Identifiable {
        let app: BackgroundApp
        let cpu: Double
        var id: pid_t { app.id }
    }

    @ObservedObject var model: CareModel
    @State private var measuring = false
    @State private var rows: [Measurement] = []
    @State private var status: String?
    @State private var selected: BackgroundApp?
    @State private var confirming = false

    private static let minimumCPU = 50.0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(model.isCPUPinned
                 ? "MacのCPU使用率が90%以上で30秒続いています。"
                 : "MacのCPU使用率が90%以上で30秒続くと、使用率を調べられます。")
                .font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("バックグラウンドアプリを調べる") { Task { await refresh() } }
                    .disabled(!model.isCPUPinned || measuring)
                if measuring { ProgressView().controlSize(.small).accessibilityLabel("計測中") }
            }
            if let status { Text(status).font(.callout).foregroundStyle(.secondary) }
            if !rows.isEmpty {
                Text("アプリ本体が使用したCPUを1コア換算で表示しています。")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(rows) { row in
                    HStack(spacing: 10) {
                        Text(row.app.name).lineLimit(1)
                        Spacer()
                        Text(row.cpu.formatted(.number.precision(.fractionLength(0))) + "%")
                            .monospacedDigit().foregroundStyle(.secondary)
                        Button("終了…") {
                            selected = row.app
                            confirming = true
                        }
                        .accessibilityLabel("\(row.app.name)を終了")
                        .disabled(!model.isCPUPinned || measuring)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .alert("アプリを終了しますか？", isPresented: $confirming, presenting: selected) { app in
            Button("キャンセル", role: .cancel) {}
            Button("通常終了を依頼", role: .destructive) { Task { await terminate(app) } }
        } message: { app in
            Text("\(app.name)のCPU使用率と起動状態を再確認し、通常終了を依頼します。未保存の変更があれば、アプリ側で保存してください。")
        }
    }

    @MainActor
    private func refresh() async {
        guard model.isCPUPinned, !measuring else { return }
        measuring = true
        status = nil
        rows = []
        defer { measuring = false }

        let workspace = NSWorkspace.shared
        let frontPID = workspace.frontmostApplication?.processIdentifier
        let apps = workspace.runningApplications.compactMap { BackgroundApp($0, protectedPID: frontPID) }
        guard !apps.isEmpty else {
            status = "確認できるバックグラウンドアプリはありません。"
            return
        }
        let readings = await ProcessCPUSample.measure(apps.map(\.id))
        rows = apps.compactMap { app in
            guard let cpu = readings[app.id], cpu >= Self.minimumCPU,
                  Self.currentApplication(matching: app) != nil else { return nil }
            return Measurement(app: app, cpu: cpu)
        }.sorted { $0.cpu > $1.cpu }
        if readings.isEmpty {
            status = "アプリのCPU使用率を取得できませんでした。"
        } else if readings.count < apps.count {
            status = "一部のアプリはCPU使用率を取得できませんでした。"
        } else if rows.isEmpty {
            status = "1コア換算で50%以上を使っているアプリはありません。"
        }
    }

    @MainActor
    private func terminate(_ target: BackgroundApp) async {
        guard model.isCPUPinned, !measuring else { return }
        measuring = true
        defer { measuring = false }
        let readings = await ProcessCPUSample.measure([target.id])
        guard model.isCPUPinned, let cpu = readings[target.id], cpu >= Self.minimumCPU,
              let application = Self.currentApplication(matching: target) else {
            rows.removeAll { $0.id == target.id }
            status = "負荷や起動状態が変わったため、終了は見送りました。"
            return
        }
        if application.terminate() {
            rows.removeAll { $0.id == target.id }
            status = "\(target.name)に通常終了を依頼しました。"
        } else {
            status = "\(target.name)に終了を依頼できませんでした。"
        }
    }

    @MainActor
    private static func currentApplication(matching target: BackgroundApp) -> NSRunningApplication? {
        guard let running = NSRunningApplication(processIdentifier: target.id),
              let current = BackgroundApp(running, protectedPID: NSWorkspace.shared.frontmostApplication?.processIdentifier),
              current.bundleIdentifier == target.bundleIdentifier, current.launchDate == target.launchDate else { return nil }
        return running
    }
}
