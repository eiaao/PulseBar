// ui <进程号> texts | press <按钮文字> | popover <按钮文字>：用辅助功能操作测试应用，不动鼠标。
// popover 打开弹窗，把里面的文字打出来，再点按钮；别的窗口一激活弹窗就会关，关了就重开。
import ApplicationServices
import Foundation

let arguments = CommandLine.arguments
let app = AXUIElementCreateApplication(pid_t(arguments[1])!)

func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var out: CFTypeRef?
    AXUIElementCopyAttributeValue(element, name as CFString, &out)
    return out
}
func children(_ element: AXUIElement) -> [AXUIElement] { value(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
func all(_ element: AXUIElement) -> [AXUIElement] { [element] + children(element).flatMap(all) }
func label(_ element: AXUIElement) -> String {
    [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].compactMap { value(element, $0).map { "\($0)" } }.filter { !$0.isEmpty }.joined(separator: " | ")
}
// 弹窗挂在状态栏图标下面。
let statusItems = value(app, "AXExtrasMenuBar").map { children($0 as! AXUIElement) } ?? []
func elements() -> [AXUIElement] { ((value(app, kAXWindowsAttribute) as? [AXUIElement] ?? []) + statusItems).flatMap(all) }
func button(_ text: String) -> AXUIElement? {
    elements().first { label($0).hasPrefix(text) && [kAXButtonRole, kAXCheckBoxRole].contains(value($0, kAXRoleAttribute) as? String ?? "") }
}
func printTexts() {
    for text in elements().map({ "\(value($0, kAXRoleAttribute) as? String ?? ""): \(label($0))" }) where !text.hasSuffix(": ") { print(text) }
}

switch arguments[2] {
case "popover":
    for _ in 0..<8 {
        AXUIElementPerformAction(statusItems[0], kAXPressAction as CFString)
        Thread.sleep(forTimeInterval: 0.8)
        guard let found = button(arguments[3]) else { continue }
        printTexts()
        AXUIElementPerformAction(found, kAXPressAction as CFString) // 点“退出”时应用先没了，会返回失败，所以不看结果
        exit(0)
    }
    print("no button in the popover: \(arguments[3])")
    exit(1)
case "press":
    guard let found = button(arguments[3]) else { print("no button: \(arguments[3])"); exit(1) }
    AXUIElementPerformAction(found, kAXPressAction as CFString)
default: printTexts()
}
