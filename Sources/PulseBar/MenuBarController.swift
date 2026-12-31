import AppKit
import SwiftUI

@MainActor
final class MenuBarController: NSObject {
    private let state: AppState
    private let statusItem: NSStatusItem
    private let popover: NSPopover
    private var observations: [NSKeyValueObservation] = []
    /// 真实状态栏此刻是深是浅，由 macOS 按壁纸决定。
    private var statusBarIsDark = true

    init(state: AppState) {
        self.state = state
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.popover = NSPopover()
        super.init()

        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = NSSize(width: 408, height: 560)
        popover.contentViewController = NSHostingController(rootView: PopoverRootView(state: state))

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.imagePosition = .imageOnly
        }

        state.onMenuBarNeedsUpdate = { [weak self] in
            self?.renderStatusItem()
        }
        I18n.shared.onChange = { [weak self] in
            self?.renderStatusItem()
            SettingsWindow.updateTitle()
            PulseBarApp.updateMenuTitles()
        }
        observeAppearance()
        renderStatusItem()
        HotKeyCenter.shared.onPress = { [weak self] in self?.toggleByHotKey() }
        state.resumeHotKey()
        SettingsWindow.configure(state: state) { [popover] in popover.performClose(nil) }
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            Task { await state.refreshOnPopoverOpen() }
        }
    }

    /// 用快捷键关闭时，把焦点还给原来的应用，可以接着打字。
    private func toggleByHotKey() {
        let wasShown = popover.isShown
        togglePopover(nil)
        if wasShown, !SettingsWindow.isVisible { NSApp.hide(nil) }
    }

    private func observeAppearance() {
        state.onAppearanceChange = { [weak self] in self?.applyAppearance() }
        applyAppearance()
        observations = [
            NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.applyAppearance() }
            },
            statusItem.button!.observe(\.effectiveAppearance, options: .initial) { [weak self] button, _ in
                MainActor.assumeIsolated {
                    guard let self, self.statusBarIsDark != button.effectiveAppearance.isDark else { return }
                    self.statusBarIsDark.toggle()
                    self.renderStatusItem()
                }
            },
        ]
    }

    private func applyAppearance() {
        // 弹窗不指定时会跟着状态栏的深浅走，而不是跟着系统，所以总要给明确的值。
        popover.appearance = state.appearanceMode.appearance ?? NSApp.effectiveAppearance
        SettingsWindow.apply(state.appearanceMode)
    }

    func renderStatusItem() {
        guard let button = statusItem.button else { return }
        let segments = state.statusStrip
        button.toolTip = state.statusStripTip
        button.setAccessibilityLabel(["PulseBar", state.statusStripTip].compactMap(\.self).joined(separator: "\n"))

        if segments.isEmpty {
            let symbol = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: "PulseBar")
            symbol?.isTemplate = true
            button.image = symbol
            button.title = ""
            return
        }

        button.image = StatusStrip.draw(segments, onDark: statusBarIsDark)
        button.title = ""
    }
}
