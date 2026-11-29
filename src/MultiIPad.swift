import AppKit

/// 多 iPad 的可选模块：只在设置里启用后才接管。
/// 默认关闭时，PadLink 继续走原来的单 iPad 路径，不经过这里。
final class MultiIPadController {

    var isEnabled: Bool { Store.shared.settings.multiIPad?.enabled == true }

    func liveDevices() -> [IPadDevice] {
        SidecarBridge.shared.apiDevices()
    }

    /// 把当前看到的设备合并进 knownIPads；离线设备也留着，方便下次显示。
    @discardableResult
    func refreshKnown() -> [(device: IPadDevice, online: Bool)] {
        let live = liveDevices()
        var known = Store.shared.settings.multiIPad?.knownIPads ?? []
        let before = known
        for device in live {
            if let index = known.firstIndex(where: { $0.id == device.id }) {
                known[index] = device
            } else {
                known.append(device)
            }
        }
        // 设备没变化就不写设置、不广播；管理窗口反复刷新时不白做功。
        if known != before, var multi = Store.shared.settings.multiIPad {
            multi.knownIPads = known
            Store.shared.mutate { $0.multiIPad = multi }
        }
        return mergedDevices(live: live, known: known)
    }

    func displayDevices() -> [(device: IPadDevice, online: Bool)] {
        mergedDevices(live: liveDevices(),
                      known: Store.shared.settings.multiIPad?.knownIPads ?? [])
    }

    private func mergedDevices(live: [IPadDevice],
                               known: [IPadDevice]) -> [(device: IPadDevice, online: Bool)] {
        var rows: [(device: IPadDevice, online: Bool)] = live.map { ($0, true) }
        for device in known where !rows.contains(where: { $0.device.id == device.id }) {
            rows.append((device, false))
        }
        return rows
    }

    /// 自动连接的目标：首选优先；首选不在时，只有一台才连；多台不猜。
    func resolveTarget() -> IPadDevice? {
        guard let multi = Store.shared.settings.multiIPad, multi.enabled else { return nil }
        let live = liveDevices()
        if let id = multi.preferredIPadID,
           let device = live.first(where: { $0.id == id }) {
            return device
        }
        let legacy = Store.shared.settings.ipadName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !legacy.isEmpty {
            let matches = live.filter { $0.name.caseInsensitiveCompare(legacy) == .orderedSame }
            // 同名设备只能按名字认；有两台同名时不能 first，否则会连到另一台。
            if matches.count == 1 { return matches[0] }
        }
        return live.count == 1 ? live[0] : nil
    }

    func setEnabled(_ enabled: Bool) {
        var multi = Store.shared.settings.multiIPad ?? MultiIPadSettings()
        multi.enabled = enabled
        if enabled, multi.preferredIPadID == nil {
            // 第一次启用时，把旧的单 iPad 名字接成首选，避免用户还要再选一次。
            let legacy = Store.shared.settings.ipadName
            let matches = liveDevices().filter {
                $0.name.caseInsensitiveCompare(legacy) == .orderedSame
            }
            // 同名有两台时不猜，留给管理窗口让用户按 ID 选。
            if matches.count == 1 { multi.preferredIPadID = matches[0].id }
        }
        Store.shared.mutate { $0.multiIPad = multi }
        log("多 iPad 管理：\(enabled ? "已启用" : "已关闭，回到单 iPad 路径")")
    }

    func setPreferred(_ device: IPadDevice) {
        var multi = Store.shared.settings.multiIPad ?? MultiIPadSettings()
        multi.preferredIPadID = device.id
        if let index = multi.knownIPads.firstIndex(where: { $0.id == device.id }) {
            multi.knownIPads[index] = device
        } else {
            multi.knownIPads.append(device)
        }
        Store.shared.mutate { $0.multiIPad = multi }
        log("多 iPad 管理：首选「\(device.name)」")
    }
}

/// 多 iPad 管理窗口：只负责选首选和切换；开关在设置里，未启用时菜单不会出现。
final class MultiIPadWindowController: NSWindowController {

    var onConnect: ((IPadDevice) -> Void)?
    var onPreferred: ((IPadDevice) -> Void)?
    var onRefresh: (() -> [(device: IPadDevice, online: Bool)])?

    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let deviceStack = NSStackView()
    private let refreshButton = NSButton(title: "刷新设备", target: nil, action: nil)
    private var rows: [(device: IPadDevice, online: Bool)] = []
    private var radioButtons: [NSButton] = []
    private var activeID: String?
    private var preferredID: String?
    private var enabled = false

    convenience init() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 540, height: 430),
                            styleMask: [.titled, .closable],
                            backing: .buffered, defer: false)
        panel.title = "多 iPad 管理"
        self.init(window: panel)
        buildUI()
    }

    private func buildUI() {
        guard let content = window?.contentView else { return }
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 12
        root.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            root.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            root.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -18)
        ])

        let title = NSTextField(labelWithString: "多 iPad")
        title.font = NSFont.systemFont(ofSize: 16, weight: .semibold)
        root.addArrangedSubview(title)

        let hint = NSTextField(wrappingLabelWithString:
            "开关在设置的「连接」里：勾「启用多 iPad 管理」后，这里才能选首选和连接。设备按 ID 区分，改名不影响首选。")
        hint.font = NSFont.systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.maximumNumberOfLines = 0
        root.addArrangedSubview(hint)

        refreshButton.target = self
        refreshButton.action = #selector(refreshClicked)
        root.addArrangedSubview(refreshButton)

        statusLabel.font = NSFont.systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.maximumNumberOfLines = 0
        root.addArrangedSubview(statusLabel)

        deviceStack.orientation = .vertical
        deviceStack.alignment = .leading
        deviceStack.spacing = 8
        root.addArrangedSubview(deviceStack)

        let close = NSButton(title: "关闭", target: self, action: #selector(closeClicked))
        close.keyEquivalent = "\u{1b}"
        root.addArrangedSubview(close)
    }

    func reload(rows: [(device: IPadDevice, online: Bool)],
                activeID: String?, preferredID: String?, enabled: Bool) {
        self.rows = rows
        self.activeID = activeID
        self.preferredID = preferredID
        self.enabled = enabled
        radioButtons = []
        if !enabled {
            statusLabel.stringValue = "还没启用。先到设置的「连接」里勾上「启用多 iPad 管理」，再来选首选和连接。"
        } else {
            statusLabel.stringValue = rows.isEmpty
                ? "没有发现 iPad。先让 Mac 和 iPad 登录同一 Apple 账户，并在系统里配对随航。"
                : "共 \(rows.count) 台。圆点=首选，连接=现在切到这台。"
        }
        for view in deviceStack.arrangedSubviews {
            deviceStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        guard !rows.isEmpty else { return }
        for (index, row) in rows.enumerated() {
            deviceStack.addArrangedSubview(makeRow(index: index, device: row.device, online: row.online))
        }
    }

    private func makeRow(index: Int, device: IPadDevice, online: Bool) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8

        let radio = NSButton(radioButtonWithTitle: device.name,
                             target: self, action: #selector(preferredClicked(_:)))
        radio.tag = index
        radio.state = device.id == preferredID ? .on : .off
        radio.isEnabled = online && enabled
        radioButtons.append(radio)
        row.addArrangedSubview(radio)

        let model = device.model.map { " · \($0)" } ?? ""
        let state = online ? "" : " · 上次见过，当前离线"
        let info = NSTextField(labelWithString: model + state)
        info.font = NSFont.systemFont(ofSize: 11)
        info.textColor = .secondaryLabelColor
        row.addArrangedSubview(info)

        if device.id == activeID {
            let active = NSTextField(labelWithString: "已连接")
            active.font = NSFont.systemFont(ofSize: 11, weight: .medium)
            active.textColor = .systemGreen
            row.addArrangedSubview(active)
        } else {
            let connect = NSButton(title: "连接", target: self, action: #selector(connectClicked(_:)))
            connect.tag = index
            connect.isEnabled = online && enabled
            row.addArrangedSubview(connect)
        }
        return row
    }

    @objc private func preferredClicked(_ sender: NSButton) {
        guard rows.indices.contains(sender.tag) else { return }
        preferredID = rows[sender.tag].device.id
        for radio in radioButtons {
            radio.state = (radio.tag == sender.tag) ? .on : .off
        }
        onPreferred?(rows[sender.tag].device)
    }

    @objc private func connectClicked(_ sender: NSButton) {
        guard rows.indices.contains(sender.tag) else { return }
        onConnect?(rows[sender.tag].device)
    }

    @objc private func refreshClicked() {
        if let rows = onRefresh?() {
            reload(rows: rows, activeID: activeID, preferredID: preferredID,
                   enabled: enabled)
        }
    }

    @objc private func closeClicked() {
        window?.orderOut(nil)
    }
}
