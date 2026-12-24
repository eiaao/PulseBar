import Observation
import ServiceManagement

/// 登录时打开。不另存设置：开没开以系统为准，用户可能在系统设置里关掉。
@MainActor
@Observable
final class LoginItem {
    private(set) var isOn = false
    /// 登记过，但用户在系统设置里关掉了；只能去那里重新打开。
    private(set) var needsApproval = false
    private(set) var problem: LocalizedMessage?

    private let service: any LoginService

    init(service: any LoginService = SMAppService.mainApp) {
        self.service = service
        refresh()
    }

    func refresh() {
        let status = service.status
        isOn = status == .enabled
        needsApproval = status == .requiresApproval
    }

    func set(_ on: Bool) {
        problem = nil
        do {
            if on { try service.register() } else { try service.unregister() }
        } catch {
            problem = LocalizedMessage(error)
        }
        refresh()
    }
}

/// 测试里换成假的，不动这台电脑的登录项。
protocol LoginService {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginService {}
