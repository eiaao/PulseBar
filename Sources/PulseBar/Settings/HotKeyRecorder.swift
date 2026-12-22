import AppKit
import SwiftUI

/// 点一下开始录制，按下新的组合就生效；Esc 取消。
struct HotKeyRecorder: View {
    let state: AppState
    @State private var monitor: Any?
    @State private var hint: LocalizedMessage?

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 6) {
                Button(action: { monitor == nil ? start() : stop() }) {
                    Text(monitor != nil ? t("hotkey.recording") : state.hotKey?.title.text ?? t("hotkey.set"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(monitor != nil ? Theme.cyan : Theme.textPrimary)
                        .frame(minWidth: 92)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.ink(0.07)))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(monitor != nil ? Theme.cyan : Theme.hairline, lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(monitor != nil ? t("hotkey.cancelHint") : t("hotkey.recordHint"))
                .accessibilityLabel(t("hotkey.accessibilityLabel"))
                .accessibilityValue(state.hotKey?.title.text ?? t("hotkey.notSet"))
                if monitor == nil, state.hotKey != nil {
                    RowIconButton(symbol: "xmark", help: t("hotkey.clear")) { hint = state.setHotKey(nil) }
                }
            }
            if let message = hint ?? state.hotKeyError {
                Text(message.text).font(.system(size: 11)).foregroundStyle(Theme.amber)
            }
        }
        .onDisappear(perform: stop)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in stop() }
    }

    private func start() {
        hint = nil
        state.pauseHotKey() // 否则按下现在的组合会直接打开弹窗，录不到
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53, event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]) { // Esc
                stop()
                return nil
            }
            do {
                let hotKey = try HotKey(recording: event)
                endRecording()
                hint = state.setHotKey(hotKey)
            } catch {
                hint = LocalizedMessage(error)
            }
            return nil
        }
    }

    /// 取消录制，恢复原来的快捷键。
    private func stop() {
        guard monitor != nil else { return }
        endRecording()
        hint = nil
        state.resumeHotKey()
    }

    private func endRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
