import AppKit
import Combine
import SwiftUI

@main
enum Launcher {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let model = CareModel()
    private let popover = NSPopover()
    private var item: NSStatusItem?
    private var panel: NSWindow?
    private var subscription: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let entry = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item = entry
        if let button = entry.button {
            button.imagePosition = .imageLeading
            button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            button.target = self
            button.action = #selector(togglePopover)
            button.setAccessibilityLabel("Mac Resource Care")
        }
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: MonitorView(model: model, openPanel: { [weak self] tab in
            self?.openPanel(tab)
        }, quit: { NSApp.terminate(nil) }))
        subscription = model.$sample.combineLatest(model.$isCPUPinned).sink { [weak self] sample, pinned in
            guard let button = self?.item?.button else { return }
            button.title = " CPU \(CareModel.cpuText(sample.cpuPercent))  メモリ \(CareModel.capacity(sample.availableMemoryBytes))"
            button.image = NSImage(systemSymbolName: pinned ? "exclamationmark.circle" : "waveform.path.ecg",
                                   accessibilityDescription: nil)
            button.toolTip = pinned ? "Mac Resource Care · CPUの高負荷が続いています" : "Mac Resource Care · CPU使用率と空きメモリ"
        }
        model.startMonitoring()
        if !UserDefaults.standard.bool(forKey: "openedBefore") {
            UserDefaults.standard.set(true, forKey: "openedBefore")
            openPanel(.settings)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openPanel(model.tab)
        return true
    }

    @objc private func togglePopover() {
        guard let button = item?.button else { return }
        if popover.isShown { popover.performClose(nil) }
        else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func openPanel(_ tab: PanelTab) {
        popover.performClose(nil)
        model.tab = tab
        if panel == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 630),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
            window.title = "Mac Resource Care"
            window.contentViewController = NSHostingController(rootView: PanelView(model: model))
            window.setContentSize(NSSize(width: 620, height: 630))
            window.contentMinSize = NSSize(width: 560, height: 445)
            window.isReleasedWhenClosed = false
            window.center()
            window.setFrameAutosaveName("MacResourceCarePanel")
            panel = window
        }
        NSApp.activate(ignoringOtherApps: true)
        panel?.makeKeyAndOrderFront(nil)
    }
}
