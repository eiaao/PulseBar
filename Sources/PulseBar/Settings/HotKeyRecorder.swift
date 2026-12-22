import AppKit
import SwiftUI

/// 点一下开始录制，按下新的组合就生效；Esc 取消。
struct HotKeyRecorder: View {
    let state: AppState
    @State private var monitor: Any?
    @State private var hint: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 6) {
                Button(action: { monitor == nil ? start() : stop() }) {
                    Text(monitor != nil ? "按下新的组合…" : state.hotKey?.title ?? "点击设置")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(monitor != nil ? Theme.cyan : Theme.textPrimary)
                        .frame(minWidth: 92)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.ink(0.07)))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(monitor != nil ? Theme.cyan : Theme.hairline, lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(monitor != nil ? "按 Esc 取消" : "点击后按下新的组合")
                .accessibilityLabel("打开弹窗的快捷键")
                .accessibilityValue(state.hotKey?.title ?? "未设置")
                if monitor == nil, state.hotKey != nil {
                    RowIconButton(symbol: "xmark", help: "不用快捷键") { hint = state.setHotKey(nil) }
                }
            }
            if let message = hint ?? state.hotKeyError {
                Text(message).font(.system(size: 11)).foregroundStyle(Theme.amber)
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
                hint = error.localizedDescription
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
