import AppKit
import SwiftUI

/// 设置 → 设备：开关同步、同步码、其他电脑。
struct DevicesPane: View {
    let state: AppState
    @State private var codeInput = ""
    @State private var addressInput = ""
    @State private var nameInput = ""
    @State private var aliasInput = ""
    /// 写进 status.json 的别名：本机的，和正在改的那台的。
    @State private var localAlias = ""
    @State private var remoteAlias = ""
    @State private var aliasing: SyncDevice?
    @State private var isChangingCode = false
    @State private var isLeaving = false
    @State private var isBusy = false
    @State private var isCopied = false
    @State private var renaming: SyncDevice?
    @State private var removing: SyncDevice?
    @State private var error: LocalizedMessage?
    /// 因为内容异常没有同步的请求数。
    @State private var skipped = 0

    private var sync: SyncCenter { state.sync }

    var body: some View {
        SettingsPage(title: t("settings.pane.devices"), subtitle: t("devices.subtitle")) {
        } content: {
            if let problem = error ?? sync.problem {
                SettingsProblem(text: problem.text) {}
            }
            if sync.isOn { running } else { off }
        }
        .disabled(isBusy)
        .onAppear {
            nameInput = sync.deviceName
            localAlias = state.machineAliases[sync.me] ?? ""
        }
        .task(id: sync.isOn) { skipped = sync.isOn ? await state.unsyncableRequests() : 0 }
        .confirmationDialog(t("devices.leaveTitle"), isPresented: $isLeaving) {
            Button(t("devices.leave"), role: .destructive) { attempt { try await sync.leave() } }
        } message: { Text(t("devices.leaveDetail")) }
        .confirmationDialog(t("devices.removeTitle", ["device": removing?.title ?? ""]),
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { device in
            Button(t("common.remove"), role: .destructive) { attempt { try await sync.remove(device.id) } }
        } message: { _ in Text(t("devices.removeDetail")) }
        .alert(t("devices.rename"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { device in
            TextField(device.name, text: $aliasInput)
            Button(t("common.save")) { attempt { [aliasInput] in try await sync.rename(device.id, to: aliasInput) } }
            Button(t("common.cancel"), role: .cancel) {}
        }
        .alert(t("devices.alias"), isPresented: Binding(get: { aliasing != nil }, set: { if !$0 { aliasing = nil } }), presenting: aliasing) { device in
            TextField(SyncID.machine(device: device.id, os: device.os), text: $remoteAlias)
            Button(t("common.save")) { state.setMachineAlias(remoteAlias, for: device.id) }
            Button(t("common.cancel"), role: .cancel) {}
        } message: { _ in Text(t("devices.aliasDetail")) }
        .sheet(isPresented: $isChangingCode) { changeCode }
    }

    // MARK: 没打开

    private var aliasRow: some View {
        SettingsRow(title: t("devices.alias"), detail: t("devices.aliasDetail")) {
            TextField(SyncID.machine(device: sync.me, os: "macos"), text: $localAlias).textFieldStyle(.roundedBorder).frame(width: 200)
                .onSubmit {
                    state.setMachineAlias(localAlias, for: sync.me)
                    localAlias = state.machineAliases[sync.me] ?? ""
                }
                .accessibilityLabel(t("devices.alias"))
        }
    }

    @ViewBuilder
    private var off: some View {
        SettingsGroup(title: t("devices.off.title")) {
            VStack(alignment: .leading, spacing: 12) {
                Text(t("devices.off.detail")).font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                Button(t("devices.start")) { join(.generate()) }.buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            SettingsRow(title: t("devices.join.title"), detail: t("devices.join.detail")) { codeField(t("devices.join")) }
        }
        SettingsGroup(title: t("devices.this")) { aliasRow }
    }

    private func codeField(_ action: String) -> some View {
        HStack(spacing: 8) {
            TextField("XXXX-XXXX-XXXX-XXXX", text: $codeInput)
                .font(.system(size: 12, design: .monospaced)).textFieldStyle(.roundedBorder).frame(width: 178)
                .onSubmit { joinInput() }
                .accessibilityLabel(t("devices.code"))
            Button(action) { joinInput() }.disabled(codeInput.isEmpty)
        }
        .fixedSize()
    }

    private func joinInput() {
        guard let code = SyncCode(codeInput) else { return error = LocalizedMessage("devices.codeInvalid") }
        join(code)
    }

    private func join(_ code: SyncCode) {
        attempt {
            try await sync.join(code)
            codeInput = ""
            isChangingCode = false
        }
    }

    // MARK: 打开以后

    @ViewBuilder
    private var running: some View {
        SettingsGroup(title: t("devices.this")) {
            SettingsRow(title: t("devices.code"), detail: t("devices.codeDetail")) {
                HStack(spacing: 8) {
                    Text(sync.code?.display ?? "—").font(.system(size: 13, weight: .semibold, design: .monospaced)).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
                    RowIconButton(symbol: isCopied ? "checkmark" : "doc.on.doc", help: t("devices.copy")) { copyCode() }
                    Button(t("devices.change")) { isChangingCode = true }.controlSize(.small)
                }
                .fixedSize()
            }
            SettingsRow(title: t("devices.name"), detail: t("devices.nameDetail")) {
                TextField(t("devices.name"), text: $nameInput).textFieldStyle(.roundedBorder).frame(width: 200)
                    .onSubmit { saveName() }
            }
            aliasRow
            SettingsRow(title: t("devices.address"), detail: t("devices.addressDetail")) {
                Text(address ?? "—")
                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
            }
        }
        SettingsGroup(title: t("devices.others")) {
            ForEach(sync.devices) { row($0) }
            // 行里只用随列表取出来的值，不回头查：一项被去掉时，SwiftUI 可能先重算它的行再撤掉。
            ForEach(sync.links.filter { link in !sync.devices.contains { $0.id == link.key } }.sorted { $0.key < $1.key }, id: \.key) { _, link in
                pending(t("devices.nearby"), link)
            }
            ForEach(sync.addresses.sorted { $0.key < $1.key }, id: \.key) { address, link in
                HStack {
                    pending(address, link)
                    RowIconButton(symbol: "xmark", help: t("common.remove")) { sync.forget(address: address) }
                }
            }
            if sync.devices.isEmpty, sync.links.isEmpty, sync.addresses.isEmpty {
                Text(t("devices.none")).font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            SettingsRow(title: t("devices.manual"), detail: t("devices.manualDetail")) {
                HStack(spacing: 8) {
                    TextField("192.168.1.20:52000", text: $addressInput).font(.system(size: 12, design: .monospaced)).textFieldStyle(.roundedBorder).frame(width: 178)
                        .onSubmit { connect() }
                        .accessibilityLabel(t("devices.address"))
                    Button(t("devices.connect")) { connect() }.disabled(addressInput.isEmpty)
                }
                .fixedSize()
            }
        }
        if !sync.removed.isEmpty {
            SettingsGroup(title: t("devices.removed")) {
                ForEach(sync.removed.sorted { $0.key < $1.key }, id: \.key) { id, name in
                    HStack {
                        Text(name).font(.system(size: 13)).foregroundStyle(Theme.textPrimary)
                        Spacer()
                        Button(t("devices.restore")) { attempt { try await sync.restore(id) } }.controlSize(.small)
                    }
                }
            }
        }
        if skipped > 0 { Text(t("devices.skipped", ["count": skipped])).font(.system(size: 11)).foregroundStyle(Theme.amber) }
        Button(t("devices.leave")) { isLeaving = true }
    }

    private var address: String? {
        guard let host = LocalAddress.current, let port = sync.port else { return nil }
        return "\(host):\(port)"
    }

    private func row(_ device: SyncDevice) -> some View {
        let link = sync.links[device.id]
        return HStack(spacing: 10) {
            Image(systemName: DeviceIcon.symbol(device.os)).font(.system(size: 17)).foregroundStyle(link == .online ? Theme.emerald : Theme.textMuted).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.title).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                Text("\(status(device, link)) · \(machine(device))").font(.system(size: 11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                if abs(device.clockOffset) > 300 {
                    Text(t("devices.clock", ["count": Int((abs(device.clockOffset) / 60).rounded())])).font(.system(size: 11)).foregroundStyle(Theme.amber)
                }
            }
            Spacer(minLength: 0)
            RowMenu {
                Button(t("devices.rename")) {
                    aliasInput = device.alias ?? ""
                    renaming = device
                }
                Button(t("devices.alias")) {
                    remoteAlias = state.machineAliases[device.id] ?? ""
                    aliasing = device
                }
                Divider()
                Button(t("common.remove"), role: .destructive) { removing = device }
            }
        }
    }

    private func machine(_ device: SyncDevice) -> String {
        let id = SyncID.machine(device: device.id, os: device.os)
        return state.machineAliases[device.id].map { "\($0) (\(id))" } ?? id
    }

    private func status(_ device: SyncDevice, _ link: SyncCenter.Link?) -> String {
        let when = QuotaFormat.ago(device.syncedAt)
        return switch link {
        case .online: "\(t("devices.online")) · \(when)"
        case .connecting: "\(t("devices.connecting")) · \(when)"
        case let .failed(reason): "\(reason.text) · \(when)"
        case nil: "\(t("devices.offline")) · \(when)"
        }
    }

    private func pending(_ title: String, _ link: SyncCenter.Link) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "dot.radiowaves.left.and.right").font(.system(size: 14)).foregroundStyle(Theme.textMuted).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13)).foregroundStyle(Theme.textPrimary)
                if case let .failed(reason) = link {
                    Text(reason.text).font(.system(size: 11)).foregroundStyle(Theme.amber).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(t("devices.connecting")).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var changeCode: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(t("devices.changeTitle")).font(.system(size: 15, weight: .bold))
            Text(t("devices.changeDetail")).font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            codeField(t("devices.join"))
            if let error { Text(error.text).font(.system(size: 11)).foregroundStyle(Theme.amber) }
            HStack {
                Button(t("devices.generate")) { join(.generate()) }
                Spacer()
                Button(t("common.cancel"), role: .cancel) { isChangingCode = false }
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    // MARK: 操作

    private func connect() {
        guard SyncCenter.endpoint(addressInput) != nil else { return error = LocalizedMessage("devices.addressInvalid") }
        error = nil
        sync.connect(to: addressInput.trimmingCharacters(in: .whitespaces))
        addressInput = ""
    }

    private func saveName() {
        let name = nameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { nameInput = sync.deviceName } else if name != sync.deviceName { sync.deviceName = name }
    }

    private func copyCode() {
        guard let code = sync.code else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code.display, forType: .string)
        isCopied = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            isCopied = false
        }
    }

    private func attempt(_ action: @escaping () async throws -> Void) {
        error = nil
        isBusy = true
        Task {
            do { try await action() } catch { self.error = LocalizedMessage(error) }
            isBusy = false
            nameInput = sync.deviceName
        }
    }
}

enum DeviceIcon {
    static func symbol(_ os: String) -> String { os == "windows" ? "pc" : "laptopcomputer" }
    static let several = "desktopcomputer.and.macbook"
}

/// 本机在局域网里的地址，手动连接时给另一台用。
enum LocalAddress {
    static var current: String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        for item in sequence(first: list, next: { $0?.pointee.ifa_next }).compactMap({ $0?.pointee }) {
            // en 开头的是有线和无线网卡；VPN、虚拟网卡的地址别的机器连不上。
            guard let address = item.ifa_addr, address.pointee.sa_family == UInt8(AF_INET), String(cString: item.ifa_name).hasPrefix("en"), item.ifa_flags & UInt32(IFF_RUNNING) != 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            return String(cString: host)
        }
        return nil
    }
}

/// 来自哪台电脑：一台时写名字，几台合成的写“几台机器”。宽度固定，放不下就滚动；悬停写出全部名字。
struct OriginLabel: View {
    static let width: CGFloat = 84

    let merged: MergedQuota
    /// 几台合成的卡也只写这一台。
    var only: MergedQuota.Device? = nil

    var body: some View {
        let device = only ?? (merged.devices.count == 1 ? merged.devices.first : nil)
        HStack(spacing: 3) {
            if let device { Image(systemName: DeviceIcon.symbol(device.os)).font(.system(size: 8)) }
            ScrollingText(text: device?.title ?? t("quota.devices", ["count": merged.devices.count]), size: 9.5, color: Theme.textMuted)
        }
        .font(.system(size: 9.5))
        .foregroundStyle(Theme.textMuted)
        .frame(maxWidth: Self.width, alignment: .leading)
        .hoverTip(merged.originTip)
    }
}

/// 结果来自离线的电脑时，代替额度状态：它是多久以前读到的。
struct StaleAge: View {
    let at: Date
    let now: Date

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "wifi.slash").font(.system(size: 7.5, weight: .bold))
            Text(QuotaFormat.shortAgo(at, now: now)).font(.system(size: 9, weight: .medium))
        }
        .foregroundStyle(Theme.textSecondary)
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .hoverTip("\(t("devices.offline")) · \(QuotaFormat.ago(at, now: now))", isLabel: true)
    }
}

extension View {
    /// 离线电脑的旧数值变淡；机器名和更新时间不变淡。
    func staleDimmed(_ isStale: Bool) -> some View { opacity(isStale ? 0.55 : 1) }
}
