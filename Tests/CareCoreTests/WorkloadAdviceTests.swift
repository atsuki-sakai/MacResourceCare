import XCTest
@testable import CareCore

final class WorkloadAdviceTests: XCTestCase {
    func testOnlySustainedHighMacCPURecommendsWaiting() {
        XCTAssertEqual(WorkloadAdvice.assess(recentCPUs: [20, 20, 99], pressure: .normal, processes: []).state, .measuring)
        let high = WorkloadAdvice.assess(recentCPUs: [10, 85, 90, 88], pressure: .normal, processes: [])
        XCTAssertEqual(high.state, .wait)
        XCTAssertEqual(high.averageCPU ?? 0, 87.67, accuracy: 0.01)
        XCTAssertEqual(WorkloadAdvice.assess(recentCPUs: [12, 16, 22], pressure: .normal, processes: nil).state, .ready)
    }

    func testPressureAndUnavailableSamplesCannotFalselyReportAvailableCapacity() {
        for pressure in [MemoryPressure.warning, .critical] {
            XCTAssertEqual(WorkloadAdvice.assess(recentCPUs: [nil, nil, 4], pressure: pressure, processes: []).state, .wait)
        }
        XCTAssertEqual(WorkloadAdvice.assess(recentCPUs: [1, 2, 4], pressure: .unknown, processes: []).state, .measuring)
        XCTAssertEqual(WorkloadAdvice.assess(recentCPUs: [2, 3, 4, nil], pressure: .normal, processes: []).state, .measuring)
        XCTAssertEqual(WorkloadAdvice.assess(recentCPUs: [12, .nan, 10], pressure: .normal, processes: []).state, .measuring)
        XCTAssertEqual(WorkloadAdvice.assess(recentCPUs: [85, 90, 100], pressure: .unknown, processes: []).state, .wait)
    }

    func testActiveProcessesProvideContextWithoutTriggeringWait() {
        let listing = """
          0.0 /Applications/Claude.app/Contents/MacOS/Claude
          0.4 /Applications/Codex.app/Contents/MacOS/Codex
          4.9 /Users/test/.local/bin/claude
         22.0 /opt/homebrew/bin/codex
         13.1 /Applications/ChatGPT.app/Contents/Frameworks/Codex Framework.framework/Helpers/Codex (Aperitif Renderer)
          6.1 /Applications/Claude.app/Contents/Frameworks/Claude Helper (Renderer).app/Contents/MacOS/Claude Helper (Renderer)
        141.3 /Users/test/.rustup/toolchains/stable-aarch64-apple-darwin/bin/rustc
          2.1 /Users/test/.cargo/bin/cargo
          5.0 /Applications/Xcode.app/Contents/Developer/Toolchains/xctoolchain/usr/bin/swift-frontend
         60.0 /opt/other/rustcmd
         20.0 /Applications/Notes.app/Contents/MacOS/Notes
        """
        let groups = WorkloadProcessGroup.groups(in: listing)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: groups.map { ($0.name, $0.count) }),
                       ["Codex": 2, "Claude": 1, "Rust / Cargo": 1, "ビルドツール": 1])
        XCTAssertEqual(WorkloadAdvice.assess(recentCPUs: [10, 12, 13], pressure: .normal, processes: groups).state, .ready)
    }
}
