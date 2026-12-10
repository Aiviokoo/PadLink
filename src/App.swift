//
//  PadLink · App.swift —— 界面 + 连接编排（全项目最大的一块，约 4000 行）
//  这个文件管什么：菜单栏图标与菜单、设置/帮助/退出确认/首次引导四个窗口、
//                  连接与补连的编排、无显示器模式下的虚拟屏。
//  从哪看起（按这个顺序读最省力）：
//    HelpWindowController / SettingsWindowController —— 窗口长什么样、有哪些开关
//    AppDelegate.handleStartupSelfChecks —— 启动先做哪些自检（--probe / --permaudit）
//    AppDelegate.pollUSB / pollScreen —— 每 2 秒怎么判断 iPad 走线还是走无线
//    AppDelegate.performConnect —— 发起随航连接的唯一入口，所有补连都汇到这里
//    AppDelegate.buildUI / refreshUI —— 界面怎么搭、图标怎么点亮
//  改这里的规矩：动连接时序必须重测速度（见 测试流程.md）；动界面必须重看排版。
//
import AppKit
import Carbon.HIToolbox
import Darwin
import ServiceManagement

/// 菜单、设置窗口、状态栏提示共用的版本文案
func padLinkVersionText() -> String {
    let build = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "?"
    return "PadLink \(kAppVersion) · build \(build)"
}

/// 安装脚本的临时标记：优先放当前用户的私有临时目录，不再用全局 /tmp 固定名。
/// 读取时兼容旧的 /tmp 位置，避免升级过程跨版本时认不出来。
func padLinkTempFlag(_ name: String) -> String {
    URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent(name).path
}

/// DMG 拖拽安装不会执行 install.sh，下载包会一直带着 com.apple.quarantine。
/// macOS 27 下这条属性会让辅助功能授权在重启后失效；启动时先把它清掉，再走权限检查。
/// 只处理固定的 /Applications/PadLink.app，且只删隔离属性，不碰其他 xattr 或签名。
func clearPadLinkInstallerQuarantine() -> Bool {
    guard CommandLine.arguments.count <= 1 else { return false }
    let path = "/Applications/PadLink.app"
    guard FileManager.default.fileExists(atPath: path) else { return false }

    let name = "com.apple.quarantine"
    let executable = path + "/Contents/MacOS/PadLink"
    let hasQuarantine = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW) >= 0
        || getxattr(executable, name, nil, 0, 0, XATTR_NOFOLLOW) >= 0
    guard hasQuarantine else { return false }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
    process.arguments = ["-dr", name, path]
    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        log("清除安装包隔离属性失败：\(error.localizedDescription)")
        return false
    }
    guard process.terminationStatus == 0 else {
        log("清除安装包隔离属性失败：xattr 退出 \(process.terminationStatus)")
        return false
    }
    log("已清除安装包隔离属性：\(path)")
    return true
}

/// 一个还挂着的 PadLink 安装包。volumePath 是 /Volumes/PadLink…，
/// imagePath 是当初双击的那个 .dmg；拿不到就只退出、不删文件。
struct MountedPadLinkInstaller {
    let volumePath: String
    let imagePath: String?
}

/// 找出当前挂载的 PadLink 安装卷，以及它们对应的 .dmg。
/// 只在 App 已经从 /Applications 启动时才用于清理提示，不会主动删任何东西。
func mountedPadLinkInstallers() -> [MountedPadLinkInstaller] {
    let volumes = (try? FileManager.default.contentsOfDirectory(atPath: "/Volumes")) ?? []
    let candidates = volumes.filter { name in
        guard name.hasPrefix("PadLink") else { return false }
        return FileManager.default.fileExists(atPath: "/Volumes/\(name)/PadLink.app")
    }
    guard !candidates.isEmpty else { return [] }

    // hdiutil 的 plist 把 image-path 和 system-entities 分开给，
    // 用 mount-point 把“哪个 dmg 挂在哪个卷”对上。
    var imageByMount: [String: String] = [:]
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
    process.arguments = ["info", "-plist"]
    let pipe = Pipe()
    process.standardOutput = pipe
    if (try? process.run()) != nil {
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
           let root = plist as? [String: Any],
           let images = root["images"] as? [[String: Any]] {
            for image in images {
                guard let imagePath = image["image-path"] as? String,
                      let entities = image["system-entities"] as? [[String: Any]] else { continue }
                for entity in entities {
                    guard let mount = entity["mount-point"] as? String else { continue }
                    imageByMount[URL(fileURLWithPath: mount).standardizedFileURL.path] = imagePath
                }
            }
        }
    }

    return candidates.map { name in
        let volumePath = URL(fileURLWithPath: "/Volumes/\(name)").standardizedFileURL.path
        let image = imageByMount[volumePath]
        return MountedPadLinkInstaller(volumePath: volumePath, imagePath: image)
    }
}

func padLinkFlagExists(_ name: String) -> Bool {
    let fm = FileManager.default
    return fm.fileExists(atPath: padLinkTempFlag(name))
        || fm.fileExists(atPath: "/tmp/\(name)")
}

func padLinkClearFlag(_ name: String) {
    try? FileManager.default.removeItem(atPath: padLinkTempFlag(name))
    try? FileManager.default.removeItem(atPath: "/tmp/\(name)")
}
import ApplicationServices

// MARK: - 诊断报告

enum Diagnostics {

    static func export(controller: SidecarController) -> URL? {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = "PadLink-diag-\(formatter.string(from: Date())).txt"
        let url = Log.shared.dir.appendingPathComponent(name)

        var text = ""
        text += "PadLink \(kAppVersion) 诊断报告\n"
        text += "生成时间：\(Date())\n"
        text += "系统：\(ProcessInfo.processInfo.operatingSystemVersionString)\n"
        text += "机型：\(machineModel())\n"
        text += "辅助功能权限：\(AXIsProcessTrusted() ? "已授权" : "未授权")\n"
        text += "登录项：\(LoginItem.statusText)\n"
        text += "登录项通道：\(LoginItem.channelText)\n"
        text += "登录项系统状态：\(LoginItem.mainAppStatusText)\n"
        text += "本次启动来源：\(LoginItem.launchSourceText)\n"
        text += "\n【设置】\n"
        let settings = Store.shared.settings
        text += "iPad 名称：\(settings.ipadName)\n"
        text += "插线自动连接：\(settings.autoConnect)\n"
        text += "防熄屏：\(settings.preventSleep)\n"
        text += "隐私触发角：\(settings.hotCornerEnabled ? settings.hotCorner : "关闭")\n"
        text += "\n【屏幕】\n"
        for screen in NSScreen.screens {
            text += "- \(screen.localizedName)  \(Int(screen.frame.width))x\(Int(screen.frame.height))\n"
        }
        text += "\n【USB 设备】\n"
        for device in SystemProbe.usbDevices() {
            text += "- \(device.name)  serial=\(device.serial ?? "-")\n"
        }
        text += "\n【系统菜单结构】\n"
        text += controller.axDump(ipadName: settings.ipadName)
        text += "\n【日志尾部】\n"
        text += Log.shared.tailAcross(400)
        text += "\n"

        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            log("诊断报告已写出：\(url.path)")
            return url
        } catch {
            log("诊断报告写出失败：\(error.localizedDescription)")
            return nil
        }
    }

    private static func machineModel() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buffer = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &buffer, &size, nil, 0)
        return String(cString: buffer)
    }
}

// MARK: - 菜单快捷键

/// 可自定义快捷键的菜单功能
enum ShortcutAction: String, CaseIterable {
    case connect
    case disconnect
    case mask
    case toggleMain
    case settings
    case quit

    var title: String {
        switch self {
        case .connect: return "立即连接"
        case .disconnect: return "断开随航"
        case .mask: return "锁屏"
        case .settings: return "打开设置"
        case .quit: return "退出 PadLink"
        case .toggleMain: return "主副屏切换"
        }
    }

    /// 悬停在该快捷键项上时的简洁说明
    var hint: String {
        switch self {
        case .connect: return "扫描 iPad 并立即发起随航连接。"
        case .disconnect: return "断开当前随航连接，iPad 退回待连接状态。"
        case .mask: return "所有屏一起变黑上锁；点一下、按任意键或再按一次快捷键都会弹系统验证。"
        case .toggleMain: return "手动临时互换主副屏：iPad 挪成主屏、其余屏镜像 iPad；再按一次拆回。"
        case .settings: return "打开 PadLink 设置窗口。"
        case .quit: return "退出 PadLink，关闭菜单栏图标和后台进程。"
        }
    }

    /// 默认规格串：只给三个常用动作配低冲突组合，设置和退出留空
    /// 不用 ⌃⌥：Rectangle 等窗口管理工具默认占用 ⌃⌥C / ⌃⌥D
    var defaultSpec: String {
        switch self {
        case .connect: return "ctrl+shift+c"
        case .disconnect: return "ctrl+shift+d"
        case .mask: return "ctrl+shift+l"
        case .toggleMain: return "ctrl+shift+m"
        case .settings, .quit: return ""
        }
    }
}

/// 快捷键规格串与 NSEvent 修饰键之间的转换，形如 "cmd+shift+c"
/// 把窗口摆到「鼠标所在那块屏」的正中间。
/// 在哪块屏点菜单栏，弹窗就出现在哪块屏——不再固定落在原点为 0 的主屏。
func centerOnMouseScreen(_ window: NSWindow) {
    let mouse = NSEvent.mouseLocation
    let target = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
        ?? window.screen ?? NSScreen.main
    guard let screen = target else { window.center(); return }
    let visible = screen.visibleFrame
    let size = window.frame.size
    var origin = NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2)
    // 窗口比可用区还高/还宽时贴左上，别让它跑出屏幕
    origin.x = max(visible.minX, min(origin.x, visible.maxX - size.width))
    origin.y = max(visible.minY, min(origin.y, visible.maxY - size.height))
    window.setFrameOrigin(origin)
}

struct Shortcut {
    let key: String
    let modifiers: NSEvent.ModifierFlags

    static func parse(_ spec: String) -> Shortcut? {
        var rest = spec.trimmingCharacters(in: .whitespaces).lowercased()
        guard !rest.isEmpty else { return nil }
        var flags: NSEvent.ModifierFlags = []
        // 从左往右剥掉修饰键，剩下的整段都算键名。
        // 这样 "shift++" 也能正确得到键 "+"，不会把加号当分隔符吃掉（1.7.21）
        while true {
            var matched = false
            for (name, flag) in [("cmd", NSEvent.ModifierFlags.command),
                                 ("command", .command),
                                 ("opt", .option),
                                 ("option", .option),
                                 ("alt", .option),
                                 ("ctrl", .control),
                                 ("control", .control),
                                 ("shift", .shift)] {
                let prefix = name + "+"
                if rest.hasPrefix(prefix) {
                    flags.insert(flag)
                    rest.removeFirst(prefix.count)
                    matched = true
                    break
                }
            }
            if !matched { break }
        }
        guard !rest.isEmpty else { return nil }
        return Shortcut(key: rest, modifiers: flags)
    }

    static func spec(key: String, modifiers: NSEvent.ModifierFlags) -> String {
        var parts: [String] = []
        if modifiers.contains(.control) { parts.append("ctrl") }
        if modifiers.contains(.option) { parts.append("opt") }
        if modifiers.contains(.shift) { parts.append("shift") }
        if modifiers.contains(.command) { parts.append("cmd") }
        parts.append(key)
        return parts.joined(separator: "+")
    }

    var display: String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        text += key.uppercased()
        return text
    }
}

// MARK: - 全局快捷键

/// 系统级快捷键。菜单项上的 keyEquivalent 只在「这份菜单展开着」时才响应，
/// App 在后台根本收不到——用户绑了 ⌘⇧T 按下去毫无反应就是栽在这。
/// 这里改用 Carbon 的 RegisterEventHotKey 注册真正的主键级热键，不需要额外授权。
final class GlobalHotKeys {
    static let shared = GlobalHotKeys()

    private var refs: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?
    private var actions: [UInt32: ShortcutAction] = [:]
    private var nextID: UInt32 = 1
    private var signature = ""
    /// 最近一轮没注册上的快捷键：菜单里要看得见，不能只躺在日志里（1.7.19）
    private(set) var failures: [String] = []
    /// 冲突可能是暂时的：过一会儿再试，不让用户只能重启或换键（1.7.20）
    private var retryTimer: Timer?
    private var lastAttemptAt = Date.distantPast
    weak var target: AppDelegate?

    /// 按当前设置重新注册；配置没变就直接返回（菜单刷新很频繁，没必要每次重来）
    func sync(target: AppDelegate?) {
        self.target = target
        var map: [ShortcutAction: Shortcut] = [:]
        for action in ShortcutAction.allCases {
            if let shortcut = effectiveShortcut(action) { map[action] = shortcut }
        }
        let now = map.map { "\($0.key.rawValue)=\($0.value.key)|\($0.value.modifiers.rawValue)" }
            .sorted().joined(separator: ",")
        // 配置没变但上一轮有失败时，允许定时再试；15 秒内不重复，避免高频抖动（1.7.20）
        if now == signature {
            guard !failures.isEmpty,
                  Date().timeIntervalSince(lastAttemptAt) >= 15 else { return }
        }
        signature = now
        lastAttemptAt = Date()
        retryTimer?.invalidate()
        retryTimer = nil
        failures.removeAll()
        unregisterAll()
        guard !map.isEmpty else { return }
        installHandlerIfNeeded()
        for (action, shortcut) in map {
            guard let code = Self.keyCode(for: shortcut.key) else {
                log("快捷键 \(shortcut.display) 认不出对应哪个键，跳过")
                failures.append("\(action.title) \(shortcut.display)")
                continue
            }
            let id = nextID
            nextID += 1
            var ref: EventHotKeyRef?
            // 'PLNK' 作签名，避免和别的 App 的热键撞号
            let hotKeyID = EventHotKeyID(signature: OSType(0x504C4E4B), id: id)
            let status = RegisterEventHotKey(UInt32(code), Self.carbonFlags(shortcut.modifiers),
                                             hotKeyID, GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref = ref {
                refs.append(ref)
                actions[id] = action
                log("全局快捷键已注册：\(action.title) = \(shortcut.display)")
            } else {
                log("全局快捷键注册失败：\(shortcut.display)（码 \(status)，多半被别的 App 占着）")
                failures.append("\(action.title) \(shortcut.display)")
            }
        }
        if !failures.isEmpty { scheduleRetry() }
    }

    /// 被别的 App 占住的键，等它释放后再试一次；失败还在就继续等下一轮
    private func scheduleRetry() {
        retryTimer?.invalidate()
        retryTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in
            guard let self, !self.failures.isEmpty, let target = self.target else { return }
            self.sync(target: target)
        }
    }

    /// 系统按键事件回调：只拿热键 id，真正动作丢回主线程做
    private func installHandlerIfNeeded() {
        guard handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var hotKeyID = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject),
                              EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            let id = hotKeyID.id
            DispatchQueue.main.async { GlobalHotKeys.shared.fire(id) }
            return noErr
        }, 1, &spec, nil, &handler)
    }

    private func fire(_ id: UInt32) {
        guard let action = actions[id] else { return }
        log("全局快捷键命中：\(action.title)")
        target?.performShortcutAction(action)
    }

    private func unregisterAll() {
        for ref in refs { UnregisterEventHotKey(ref) }
        refs.removeAll()
        actions.removeAll()
    }

    /// 字符 → macOS 虚拟键码（覆盖字母数字和常用键，够快捷键用）
    private static let keyCodes: [String: Int] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "+": 24, "9": 25, "7": 26,
        "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
        "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
        "m": 46, ".": 47, "tab": 48, " ": 49, "space": 49, "delete": 51, "esc": 53, "escape": 53,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
        "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        "up": 126, "down": 125, "left": 123, "right": 124, "return": 36
    ]

    /// 物理键码 → 规格串里的键名。录制时用它，标点不会因为 Shift 变成另一个字符。
    private static let keyNames: [Int: String] = [
        0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x", 8: "c", 9: "v",
        11: "b", 12: "q", 13: "w", 14: "e", 15: "r", 16: "y", 17: "t",
        18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9", 26: "7",
        27: "-", 28: "8", 29: "0", 30: "]", 31: "o", 32: "u", 33: "[", 34: "i", 35: "p",
        37: "l", 38: "j", 39: "'", 40: "k", 41: ";", 42: "\\", 43: ",", 44: "/", 45: "n",
        46: "m", 47: ".", 48: "tab", 49: "space", 51: "delete", 53: "esc",
        122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5", 97: "f6", 98: "f7", 100: "f8",
        101: "f9", 109: "f10", 103: "f11", 111: "f12",
        126: "up", 125: "down", 123: "left", 124: "right", 36: "return"
    ]

    static func keyCode(for key: String) -> Int? { keyCodes[key.lowercased()] }
    static func keyName(for code: Int) -> String? { keyNames[code] }

    /// NSEvent 修饰键 → Carbon 修饰键位
    private static func carbonFlags(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var out: UInt32 = 0
        if flags.contains(.command) { out |= UInt32(cmdKey) }
        if flags.contains(.option) { out |= UInt32(optionKey) }
        if flags.contains(.control) { out |= UInt32(controlKey) }
        if flags.contains(.shift) { out |= UInt32(shiftKey) }
        return out
    }
}

/// 快捷键显式解绑的落盘标记：和「从未定制」区分开——
/// 清空后存这个值，`effectiveShortcut` 不再回退到默认组合，避免解绑的热键又被注册上。
let shortcutUnboundSpec = "none"

/// 取某个功能当前生效的快捷键（用户改过就用用户的，否则用默认）
func effectiveShortcut(_ action: ShortcutAction) -> Shortcut? {
    // 从未定制（设置里缺这个键）才回退默认；显式解绑（"none"）或历史空串都视为不设，不再复活默认。
    guard let stored = Store.shared.settings.shortcuts[action.rawValue] else {
        return Shortcut.parse(action.defaultSpec)
    }
    guard !stored.isEmpty, stored != shortcutUnboundSpec else { return nil }
    return Shortcut.parse(stored)
}

/// 内容自上而下排列的容器（NSScrollView 的 documentView 需要翻转坐标系）
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// 递归找视图树里第一个 NSScrollView（设置窗现在外层套了横向根栈）
func firstScrollView(in view: NSView) -> NSScrollView? {
    if let s = view as? NSScrollView { return s }
    for sub in view.subviews { if let s = firstScrollView(in: sub) { return s } }
    return nil
}

/// 点击后进入「按键录制」状态的按钮：按下的组合键即为新快捷键，Esc 清除
final class ShortcutRecorderButton: NSButton {

    var onChange: ((String) -> Void)?
    private(set) var spec: String = ""

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        // 双击已绑定快捷键的按钮：直接清成「未设置」；未设置的按钮双击照常聚焦录制
        if event.clickCount == 2, !spec.isEmpty {
            apply("")
            return
        }
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    func update(spec: String) {
        self.spec = spec
        if spec.isEmpty || spec == shortcutUnboundSpec {
            title = "未设置"
        } else {
            title = Shortcut.parse(spec)?.display ?? spec
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc
            apply("")
            return
        }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // 菜单快捷键至少带一个修饰键，否则会抢走普通按键
        guard !flags.isEmpty else {
            NSSound.beep()
            return
        }
        // 优先按物理键码取键名：Shift+= 录成 "="，不会录成 "+" 再把规格串拼坏（1.7.21）
        if let key = GlobalHotKeys.keyName(for: Int(event.keyCode)) {
            apply(Shortcut.spec(key: key, modifiers: flags))
            return
        }
        guard let chars = event.charactersIgnoringModifiers?.lowercased(), !chars.isEmpty else {
            NSSound.beep()
            return
        }
        apply(Shortcut.spec(key: chars, modifiers: flags))
    }

    private func apply(_ newSpec: String) {
        update(spec: newSpec)
        onChange?(newSpec)
        window?.makeFirstResponder(nil)
    }
}

// MARK: - 使用说明窗口


// MARK: - 说明卡片（帮助窗口与设置窗口共用）

/// 层背景跟随浅色/深色动态取色的视图。
/// 注意：`layer.backgroundColor` 只在赋值时快照一次，闭包颜色的 cgColor 在视图未上屏时常按默认浅色解析，
/// 之后外观切换（或初次上屏）都不会自动刷新；这里在外观变化时按本视图自己的 effectiveAppearance 重新取色。
final class DynamicFillView: NSView {
    /// 按当前外观返回具体填充色；闭包内不要再缓存 NSColor，每次调用都解析。
    var fillResolver: ((NSAppearance) -> NSColor)? {
        didSet { applyFill() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyFill()
    }

    override func viewWillDraw() {
        super.viewWillDraw()
        applyFill()
    }

    private func applyFill() {
        guard let resolver = fillResolver else { return }
        // 注意：动态/命名颜色不能直接取 cgColor（CALayer 拿到的是不随外观刷新的静态快照）；
        // resolver 必须按外观返回具体的静态颜色，这里只做快照写入。
        layer?.backgroundColor = resolver(effectiveAppearance).cgColor
    }
}

/// 两个窗口原来各自写了一份卡片代码，一模一样（设置那份多一个代码块）。
/// 合成一处，样式只有一份，改一次两边同步。
func addInfoCard(symbol: String, title: String, body: String, code: String? = nil,
                 jumpLabel: String? = nil, jumpAction: (() -> Void)? = nil,
                 width: CGFloat, to stack: NSStackView) {
    let card = DynamicFillView()
    card.wantsLayer = true
    card.layer?.cornerRadius = 10
    card.fillResolver = { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 0.16, alpha: 1.0)
            : NSColor(white: 0.963, alpha: 1.0)
    }
    card.layer?.borderWidth = 1
    card.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.5).cgColor
    card.layer?.masksToBounds = true
    card.translatesAutoresizingMaskIntoConstraints = false
    card.widthAnchor.constraint(equalToConstant: width).isActive = true

    let inner = NSStackView()
    inner.orientation = .vertical
    inner.alignment = .leading
    inner.spacing = 5
    inner.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
    inner.translatesAutoresizingMaskIntoConstraints = false
    card.addSubview(inner)
    NSLayoutConstraint.activate([
        inner.leadingAnchor.constraint(equalTo: card.leadingAnchor),
        inner.trailingAnchor.constraint(equalTo: card.trailingAnchor),
        inner.topAnchor.constraint(equalTo: card.topAnchor),
        inner.bottomAnchor.constraint(equalTo: card.bottomAnchor)
    ])

    let headRow = NSStackView()
    headRow.orientation = .horizontal
    headRow.spacing = 7
    headRow.alignment = .centerY

    let iconView = NSImageView()
    iconView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
    iconView.contentTintColor = .controlAccentColor
    iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
    iconView.widthAnchor.constraint(equalToConstant: 17).isActive = true

    let head = NSTextField(labelWithString: title)
    head.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)

    headRow.addArrangedSubview(iconView)
    headRow.addArrangedSubview(head)
    inner.addArrangedSubview(headRow)

    let text = NSTextField(wrappingLabelWithString: body)
    text.font = NSFont.systemFont(ofSize: 12)
    text.textColor = .secondaryLabelColor
    text.maximumNumberOfLines = 0
    text.lineBreakMode = .byWordWrapping
    text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    text.preferredMaxLayoutWidth = width - 40
    text.widthAnchor.constraint(equalToConstant: width - 40).isActive = true
    inner.addArrangedSubview(text)
    // 正文与标题文字对齐，别比图标更靠左
    text.leadingAnchor.constraint(equalTo: headRow.leadingAnchor, constant: 24).isActive = true

    if let code = code {
        let codeText = NSTextField(wrappingLabelWithString: code)
        codeText.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        codeText.textColor = .labelColor
        codeText.isSelectable = true
        codeText.maximumNumberOfLines = 0
        codeText.lineBreakMode = .byCharWrapping
        codeText.preferredMaxLayoutWidth = width - 24
        codeText.widthAnchor.constraint(equalToConstant: width - 24).isActive = true
        inner.addArrangedSubview(codeText)

        let copyRow = NSStackView()
        copyRow.orientation = .horizontal
        copyRow.addArrangedSubview(CopyCodeButton(code: code))
        copyRow.addArrangedSubview(NSView())
        inner.addArrangedSubview(copyRow)
        copyRow.leadingAnchor.constraint(equalTo: headRow.leadingAnchor, constant: 24).isActive = true
    }

    if let jumpLabel = jumpLabel, let jumpAction = jumpAction {
        let linkRow = NSStackView()
        linkRow.orientation = .horizontal
        linkRow.addArrangedSubview(CardLinkButton(label: jumpLabel, onAction: jumpAction))
        linkRow.addArrangedSubview(NSView())
        inner.addArrangedSubview(linkRow)
        linkRow.leadingAnchor.constraint(equalTo: headRow.leadingAnchor, constant: 24).isActive = true
    }

    stack.addArrangedSubview(card)
    stack.setCustomSpacing(10, after: card)
}


/// 通用「失焦即收起」面板代理：焦点离开窗口就 orderOut，行为与设置窗一致。
/// 代理被窗口弱引用，用单例持有避免被释放。
final class BlurClosePanelDelegate: NSObject, NSWindowDelegate {
    static let shared = BlurClosePanelDelegate()
    func windowDidResignKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window.isVisible else { return }
        window.orderOut(nil)
    }
}

final class HelpWindowController: NSWindowController {

    private let cardWidth: CGFloat = 412

    static let tutorialURL = URL(string: "https://www.xiaohongshu.com/collection/item/6b0e24100e49000000000001?xhsshare=CopyLink&appuid=5f4a0cb3000000000100b45d&apptime=1796755547&share_id=2cd0e1e2843d40d49a6867549e8997be")!

    convenience init() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 560),
                            styleMask: [.titled, .closable],
                            backing: .buffered,
                            defer: false)
        panel.title = "PadLink 使用说明"
        centerOnMouseScreen(panel)
        panel.isReleasedWhenClosed = false
        panel.delegate = BlurClosePanelDelegate.shared
        self.init(window: panel)
        buildUI()
    }

    /// 一张卡片：左上一个彩色小图标 + 标题，下面是说明文字
    private func addCard(symbol: String, title: String, body: String, to stack: NSStackView) {
        addInfoCard(symbol: symbol, title: title, body: body, width: cardWidth, to: stack)
    }

    private func buildUI() {
        guard let window = window else { return }
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)

        let title = NSTextField(labelWithString: "怎么用")
        title.font = NSFont.systemFont(ofSize: 18, weight: .semibold)
        stack.addArrangedSubview(title)
        stack.setCustomSpacing(10, after: title)

        // 三行速读：九成人只看这一段就够了，细节卡片留在下面慢慢翻（1.5.37）
        let quick = NSTextField(wrappingLabelWithString: "插线自动连，拔线自动断，开机自己起。\n连不上先拔插一次；还不行就导出诊断报告。\n下面按场景说，细节往下翻。")
        quick.font = NSFont.systemFont(ofSize: 13)
        quick.textColor = .labelColor
        quick.translatesAutoresizingMaskIntoConstraints = false
        quick.widthAnchor.constraint(equalToConstant: cardWidth).isActive = true
        stack.addArrangedSubview(quick)
        stack.setCustomSpacing(12, after: quick)

        let tutorialRow = tutorialEntryLabel(fontSize: 12)
        stack.addArrangedSubview(tutorialRow)
        stack.setCustomSpacing(16, after: tutorialRow)

        addCard(symbol: "link", title: "第一次用",
                body: "数据线直插 iPad（不经 HUB），首次打开按引导完成三项：插线或无线点「立即连接」、开机自启已自动登记、授权辅助功能。\n1～2 秒 iPad 出现 Mac 桌面。菜单栏图标小点：绿＝已连接，灰＝没连上，橙＝插着半分钟还没连上。",
                to: stack)
        addCard(symbol: "cable.connector.slash", title: "日常插拔",
                body: "插线 1～2 秒自动接上，拔线自动断开；重启 Mac 自己起来并连上。\nWi-Fi 连着又插线，屏断一下约 2 秒接回，是在把通道换到线。中途闪一下、编号变一次，正常。\n手动点「断开随航」后不会再被自动连回；要恢复按「立即连接」或重新插线。",
                to: stack)
        addCard(symbol: "command", title: "快捷键连 / 断",
                body: "按键连和断，不用翻菜单。\n默认：⌃⇧C 立即连接，⌃⇧D 断开随航；想改在设置「菜单快捷键」里重录，Esc 清除。\n按「断开随航」后本次不再自动连回；要恢复按连接快捷键或重新插线。\n不想断开前每次弹确认，在设置勾「断连不再确认」。",
                to: stack)
        addCard(symbol: "rectangle.inset.filled.on.rectangle", title: "接了外接屏",
                body: "接 HDMI 外接屏时，iPad 自动接成第二块屏，主屏仍是外接屏，窗口可直接拖过去。\n拔 iPad 的线不会偷偷用 Wi-Fi 连回来；想拔线后继续无线用，在设置勾「有外接屏·拔线用无线」。\n排列和缩放改在「打开系统显示器设置」。",
                to: stack)
        addCard(symbol: "square.on.square", title: "多台 iPad（默认关）",
                body: "只有一台 iPad 不用管。要管多台：设置「连接」勾「启用多 iPad 管理」→「管理…」选首选、点连接。\n自动只认首选；首选不在且不止一台就不猜。设备按系统 ID 区分，改名不影响首选；同一时间只连一台。",
                to: stack)
        addCard(symbol: "lock", title: "锁屏与离开",
                body: "「锁屏」把所有屏盖黑上锁，按任意键过验证回桌面；它不断开随航，也不让 iPad 睡。\niPad 是唯一屏时别用「退出 PadLink」，画面会当场消失；要黑屏用「锁屏」。误点退出会弹确认，Esc、点窗外或「继续用」都取消。\n怕别人按断开→连接把桌面亮出来：勾「单屏拔线自动锁」。",
                to: stack)
        addCard(symbol: "keyboard", title: "没屏幕：盲输密码",
                body: "听到开机音后再等 15～20 秒，等登录窗和蓝牙键盘就绪；先连按十几次 Backspace 唤起蓝牙键盘，看键盘灯亮起确认已连上 Mac mini，再输密码回车。\n密码用小写字母加数字，少用要按 Shift 的符号。错了会响低音、框清空；对了几秒后 iPad 自己亮起来出桌面。\n最稳还是接一块屏或采集卡，盲输只是兜底。",
                to: stack)
        addCard(symbol: "exclamationmark.triangle", title: "连不上",
                body: "先点亮 iPad 屏（熄屏会被当成没插线），等 2 秒；再拔插一次数据线等 10 秒。\niPad 上关掉「随航」再打开，或重启 iPad；换个直插 Mac 的 USB 口。\n还不行：设置里点「导出诊断报告」发开发者。",
                to: stack)
        addCard(symbol: "slider.horizontal.3", title: "设置：默认就够",
                body: "装好按默认用。辅助功能必须开。其余开关默认即可，详细作用看仓库使用说明。\n快捷键被别的 App 占用时会提示，约 30 秒自动重试恢复。",
                to: stack)

        let version = NSTextField(labelWithString: padLinkVersionText())
        version.font = NSFont.systemFont(ofSize: 11)
        version.textColor = .tertiaryLabelColor
        stack.addArrangedSubview(version)

        let documentWidth: CGFloat = 460
        let document = FlippedView(frame: NSRect(x: 0, y: 0, width: documentWidth, height: 560))
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor)
        ])
        stack.layoutSubtreeIfNeeded()
        let contentHeight = max(stack.fittingSize.height, 320)

        document.frame = NSRect(x: 0, y: 0, width: documentWidth, height: contentHeight)

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: documentWidth, height: 600))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = document
        scroll.autoresizingMask = [.width, .height]
        window.contentView = scroll
        window.setContentSize(NSSize(width: documentWidth, height: min(contentHeight, 600)))
    }
}

// MARK: - 支持开发窗口

/// 二维码是打包进 App 的静态图：运行时不去联网拉图，少一条外部依赖，
/// 也不会因为某个图床挂掉变成红叉。代价是换码要重新发版——个人收款码
/// 本身就是长期有效的，这个代价可以接受。
func donateQRImage(_ name: String) -> NSImage? {
    guard let path = Bundle.main.path(forResource: name, ofType: "png", inDirectory: "donate") else {
        log("打赏二维码缺失：Resources/donate/\(name).png")
        return nil
    }
    return NSImage(contentsOfFile: path)
}

/// 一张码的卡片：二维码 + 平台名 + 一句「用哪个扫」
func addDonateCard(image: NSImage?, tint: NSColor, platform: String, hint: String,
                   side: CGFloat) -> NSView {
    let card = DynamicFillView()
    card.wantsLayer = true
    card.layer?.cornerRadius = 10
    card.layer?.borderWidth = 1
    card.layer?.borderColor = tint.withAlphaComponent(0.32).cgColor
    card.fillResolver = { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(white: 0.16, alpha: 1.0)
            : NSColor(white: 0.963, alpha: 1.0)
    }
    card.layer?.masksToBounds = true
    card.translatesAutoresizingMaskIntoConstraints = false

    let inner = NSStackView()
    inner.orientation = .vertical
    inner.alignment = .centerX
    inner.spacing = 8
    inner.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
    inner.translatesAutoresizingMaskIntoConstraints = false
    card.addSubview(inner)
    NSLayoutConstraint.activate([
        inner.leadingAnchor.constraint(equalTo: card.leadingAnchor),
        inner.trailingAnchor.constraint(equalTo: card.trailingAnchor),
        inner.topAnchor.constraint(equalTo: card.topAnchor),
        inner.bottomAnchor.constraint(equalTo: card.bottomAnchor)
    ])

    // 码固定白底：二维码在白底上才稳，不跟随深色模式反色
    let holder = NSView()
    holder.wantsLayer = true
    holder.layer?.cornerRadius = 6
    holder.layer?.backgroundColor = NSColor.white.cgColor
    holder.translatesAutoresizingMaskIntoConstraints = false
    holder.widthAnchor.constraint(equalToConstant: side).isActive = true
    holder.heightAnchor.constraint(equalToConstant: side).isActive = true

    if let image {
        let qr = NSImageView()
        qr.image = image
        qr.imageScaling = .scaleProportionallyUpOrDown
        qr.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(qr)
        NSLayoutConstraint.activate([
            qr.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: 3),
            qr.trailingAnchor.constraint(equalTo: holder.trailingAnchor, constant: -3),
            qr.topAnchor.constraint(equalTo: holder.topAnchor, constant: 3),
            qr.bottomAnchor.constraint(equalTo: holder.bottomAnchor, constant: -3)
        ])
    } else {
        // 缺图时不要给个空白方块，直接把原因写在框里
        let missing = NSTextField(wrappingLabelWithString: "码缺失\n重装一次即可")
        missing.font = NSFont.systemFont(ofSize: 11)
        missing.textColor = .secondaryLabelColor
        missing.alignment = .center
        missing.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(missing)
        NSLayoutConstraint.activate([
            missing.centerXAnchor.constraint(equalTo: holder.centerXAnchor),
            missing.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
            missing.widthAnchor.constraint(equalToConstant: side - 16)
        ])
    }
    inner.addArrangedSubview(holder)

    let name = NSTextField(labelWithString: platform)
    name.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
    name.textColor = tint
    inner.addArrangedSubview(name)

    let hintText = NSTextField(labelWithString: hint)
    hintText.font = NSFont.systemFont(ofSize: 11.5)
    hintText.textColor = .secondaryLabelColor
    inner.addArrangedSubview(hintText)

    return card
}

/// 对外链接集中管理：赞助主页与教程合集
enum PadLinkLinks {
    static let sponsorXhs = URL(string: "https://xhslink.com/o/9rBWt5kmXiy")!
    static let tutorial = HelpWindowController.tutorialURL
}

/// 虚拟屏预设逻辑分辨率（@2x 背光）：对应常见 iPad / iPhone / 笔记本的逻辑点尺寸，
/// 远程操控时选对档，桌面更容易铺满对方屏幕。
/// iPad / 笔记本为原生横屏；iPhone 为原生竖屏（宽度不足手动输入的 800pt 闸门，预设直接写入）。
struct ResolutionPreset: Equatable {
    let title: String
    let width: Int
    let height: Int
    static let all: [ResolutionPreset] = [
        ResolutionPreset(title: "iPhone 17 / 17 Pro", width: 402, height: 874),
        ResolutionPreset(title: "iPhone 17 Pro Max", width: 440, height: 956),
        ResolutionPreset(title: "iPad 11″ 基础款", width: 1180, height: 820),
        ResolutionPreset(title: "iPad 11″ Pro", width: 1194, height: 834),
        ResolutionPreset(title: "iPad 12.9″ Pro", width: 1366, height: 1024),
        ResolutionPreset(title: "笔记本 13″", width: 1440, height: 900),
        ResolutionPreset(title: "笔记本 14″", width: 1512, height: 982),
        ResolutionPreset(title: "笔记本 16″", width: 1728, height: 1117)
    ]
}

/// 教程/主页入口行：「可前往小红书搜索 Aiviokoo 进入主页查看 PadLink 教程 →」。
/// Aiviokoo 链赞助主页，PadLink 教程链教程合集；纯文字链接，不带按钮蓝框。
func tutorialEntryLabel(fontSize: CGFloat) -> NSTextField {
    let lead = "可前往小红书搜索 Aiviokoo 进入主页查看 "
    let tutorial = "PadLink 教程 →"
    let text = lead + tutorial
    let attr = NSMutableAttributedString(string: text, attributes: [
        .font: NSFont.systemFont(ofSize: fontSize),
        .foregroundColor: NSColor.tertiaryLabelColor
    ])
    let nameRange = (text as NSString).range(of: "Aiviokoo")
    if nameRange.location != NSNotFound {
        attr.addAttributes([.foregroundColor: NSColor.linkColor, .link: PadLinkLinks.sponsorXhs.absoluteString], range: nameRange)
    }
    let tRange = (text as NSString).range(of: tutorial)
    if tRange.location != NSNotFound {
        attr.addAttributes([.foregroundColor: NSColor.linkColor, .link: PadLinkLinks.tutorial.absoluteString], range: tRange)
    }
    let label = NSTextField(labelWithAttributedString: attr)
    label.isSelectable = true
    label.allowsEditingTextAttributes = true
    label.toolTip = "在浏览器打开小红书主页与教程"
    return label
}

/// 赞助面板：标题 + 说明 + 微信/支付宝二维码卡片 + 小红书入口。
/// 抽成可复用的 NSView，独立赞助窗和设置窗「关于」分区内嵌共用同一份，避免两套实现。
final class DonatePanelView: NSView {

    private static let xhsLinkURL = PadLinkLinks.sponsorXhs

    private let contentWidth: CGFloat
    private let qrSide: CGFloat
    private let titleSize: CGFloat

    init(width: CGFloat, qrSide: CGFloat, titleSize: CGFloat) {
        self.contentWidth = width
        self.qrSide = qrSide
        self.titleSize = titleSize
        super.init(frame: .zero)
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 不可用") }

    private func buildUI() {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.widthAnchor.constraint(equalToConstant: contentWidth)
        ])

        let title = NSTextField(labelWithString: "支持开发")
        title.font = NSFont.systemFont(ofSize: titleSize, weight: .semibold)
        title.toolTip = "PadLink 由 Aiviokoo 独立开发；若帮到你，欢迎赞助一杯咖啡支持后续维护与更新。"
        stack.addArrangedSubview(title)
        stack.setCustomSpacing(6, after: title)

        let sub = NSTextField(wrappingLabelWithString: "PadLink 由 Aiviokoo 独立开发。\n如果它帮您省下了便携显示器的钱、省下了折腾的时间，欢迎赞助一杯咖啡，支持后续维护与更新，感谢认可！")
        sub.font = NSFont.systemFont(ofSize: 12.5)
        sub.textColor = .secondaryLabelColor
        sub.maximumNumberOfLines = 0
        sub.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
        stack.addArrangedSubview(sub)
        stack.setCustomSpacing(16, after: sub)

        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 16
        row.distribution = .fillEqually

        let wechatTint = NSColor(srgbRed: 0.03, green: 0.76, blue: 0.38, alpha: 1.0)
        let alipayTint = NSColor(srgbRed: 0.09, green: 0.47, blue: 1.00, alpha: 1.0)
        row.addArrangedSubview(addDonateCard(image: donateQRImage("wechat"), tint: wechatTint,
                                             platform: "微信", hint: "用微信「扫一扫」", side: qrSide))
        row.addArrangedSubview(addDonateCard(image: donateQRImage("alipay"), tint: alipayTint,
                                             platform: "支付宝", hint: "用支付宝「扫一扫」", side: qrSide))
        row.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
        stack.addArrangedSubview(row)
        stack.setCustomSpacing(14, after: row)

        // 底部入口用纯文字链接（attributed link），不要按钮的边框/底色，避免出现蓝色框
        let footRow = NSStackView()
        footRow.orientation = .horizontal
        footRow.spacing = 4
        footRow.alignment = .centerY
        let footLead = NSTextField(labelWithString: "也可前往小红书搜索")
        footLead.font = NSFont.systemFont(ofSize: 11)
        footLead.textColor = .tertiaryLabelColor

        let linkAttr = NSMutableAttributedString(string: "Aiviokoo", attributes: [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.linkColor,
            .link: Self.xhsLinkURL.absoluteString
        ])
        let linkField = NSTextField(labelWithAttributedString: linkAttr)
        linkField.isSelectable = true
        linkField.allowsEditingTextAttributes = true
        linkField.toolTip = "跳转到小红书 Aiviokoo 主页置顶帖子"

        let footTail = NSTextField(labelWithString: "进入主页置顶帖子赞助一杯咖啡。")
        footTail.font = NSFont.systemFont(ofSize: 11)
        footTail.textColor = .tertiaryLabelColor
        footRow.addArrangedSubview(footLead)
        footRow.addArrangedSubview(linkField)
        footRow.addArrangedSubview(footTail)
        stack.addArrangedSubview(footRow)
    }
}

final class DonateWindowController: NSWindowController {

    private let contentWidth: CGFloat = 520

    convenience init() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 400),
                            styleMask: [.titled, .closable],
                            backing: .buffered,
                            defer: false)
        panel.title = "支持开发"
        centerOnMouseScreen(panel)
        panel.isReleasedWhenClosed = false
        panel.delegate = BlurClosePanelDelegate.shared
        self.init(window: panel)
        buildUI()
    }

    private func buildUI() {
        guard let window = window else { return }
        let innerWidth: CGFloat = contentWidth - 52

        let panel = DonatePanelView(width: innerWidth, qrSide: 158, titleSize: 19)
        panel.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(panel)
        NSLayoutConstraint.activate([
            panel.topAnchor.constraint(equalTo: container.topAnchor, constant: 22),
            panel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 26),
            panel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -26),
            panel.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -20)
        ])
        window.contentView = container
        container.layoutSubtreeIfNeeded()
        window.setContentSize(NSSize(width: contentWidth, height: panel.fittingSize.height + 42))
    }
}

// MARK: - 开机自动登录说明窗口

/// 卡片底部跳转链接：点一下打开对应系统设置面板
final class CardLinkButton: NSButton {
    private let actionBlock: () -> Void
    init(label: String, onAction: @escaping () -> Void) {
        actionBlock = onAction
        super.init(frame: .zero)
        title = label + " →"
        bezelStyle = .inline
        isBordered = false
        showsBorderOnlyWhileMouseInside = false
        focusRingType = .none
        font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        contentTintColor = .linkColor
        alignment = .left
        target = self
        action = #selector(trigger)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func trigger() { actionBlock() }
}

/// 复制按钮：点一下把命令放进剪贴板，标题短暂变成「已复制」
final class CopyCodeButton: NSButton {
    private let payload: String
    init(code: String) {
        payload = code
        super.init(frame: .zero)
        title = "复制命令"
        bezelStyle = .rounded
        font = NSFont.systemFont(ofSize: 11)
        target = self
        action = #selector(copyToPasteboard)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func copyToPasteboard() {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(payload, forType: .string)
        title = "已复制"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            self?.title = "复制命令"
        }
    }
}

/// 只讲步骤、不代做：PadLink 不碰登录密码，也不改系统设置
final class AutoLoginWindowController: NSWindowController {

    private let cardWidth: CGFloat = 412
    private var statusLabel: NSTextField?
    private var pollTimer: Timer?
    /// 上一轮轮询时 FileVault 是否开启；只在「开 → 关」跳变时把窗拉回前台。
    private var wasFileVaultOn = AutoLogin.fileVaultOn

    init() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 560),
                            styleMask: [.titled, .closable],
                            backing: .buffered,
                            defer: false)
        panel.title = "开机自动登录"
        centerOnMouseScreen(panel)
        panel.isReleasedWhenClosed = false
        panel.delegate = BlurClosePanelDelegate.shared
        super.init(window: panel)
        buildUI()
        refresh()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    required init?(coder: NSCoder) { fatalError("不支持从 nib 加载") }

    deinit {
        pollTimer?.invalidate()
    }

    /// 一张卡片：图标 + 标题 + 白话说明，必要时附一段可复制的命令或设置面板跳转
    private func addCard(symbol: String, title: String, body: String, code: String? = nil,
                         jumpLabel: String? = nil, jumpAction: (() -> Void)? = nil, to stack: NSStackView) {
        addInfoCard(symbol: symbol, title: title, body: body, code: code,
                    jumpLabel: jumpLabel, jumpAction: jumpAction, width: cardWidth, to: stack)
    }

    private func buildUI() {
        guard let window = window else { return }
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)

        let title = NSTextField(labelWithString: "开机自动登录")
        title.font = NSFont.systemFont(ofSize: 18, weight: .semibold)
        stack.addArrangedSubview(title)
        stack.setCustomSpacing(10, after: title)

        let status = NSTextField(labelWithString: "当前状态：" + AutoLogin.statusText)
        status.font = NSFont.systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        statusLabel = status
        stack.addArrangedSubview(status)


        let intro = NSTextField(wrappingLabelWithString: "PadLink 只告诉你现在开没开，不代你改系统，也不碰你的登录密码。")
        intro.font = NSFont.systemFont(ofSize: 12)
        intro.textColor = .tertiaryLabelColor
        intro.maximumNumberOfLines = 0
        intro.preferredMaxLayoutWidth = cardWidth
        intro.widthAnchor.constraint(equalToConstant: cardWidth).isActive = true
        stack.addArrangedSubview(intro)
        stack.setCustomSpacing(12, after: intro)

        addCard(symbol: "hand.raised", title: "不建议开启：能不用就不用",
                body: "自动登录＝开机直接进桌面，任何人只要重启这台 Mac 就能直接用；而且 FileVault 开着时，系统不允许开自动登录。\n只有「这台机器没有屏幕、又必须开机就能用」这种情形，并且接受下面的代价，再往下做。",
                to: stack)

        addCard(symbol: "exclamationmark.triangle", title: "先看清代价",
                body: "开启后磁盘 FileVault 关闭，系统会把登录密码的混淆副本保存在本机；拿到 root 或拆走硬盘可还原出密码。机器放在别人进不来的地方，才建议做。",
                to: stack)

        addCard(symbol: "lock.slash", title: "第一步：确认并关闭 FileVault",
                body: "普通用户 FileVault 默认就是关闭的；先到「系统设置 → 隐私与安全性 → FileVault」确认，若处于开启状态先关闭，等后台解密完成再继续。",
                jumpLabel: "打开隐私与安全性", jumpAction: openPrivacySecurityPane, to: stack)

        addCard(symbol: "lock", title: "菜单灰色、选不了怎么办",
                body: "FileVault 还开着、机器受组织描述文件管理、或账户用 Apple 账户密码登录，「自动以此身份登录」都会灰色；后两种情况无法开启自动登录。",
                to: stack)

        addCard(symbol: "person.badge.key", title: "第二步：打开自动登录",
                body: "到「系统设置 → 用户与群组」，把「自动以此身份登录」选成你的账户（" + AutoLogin.shortUserName + "），弹窗输入账户密码，下次重启生效。",
                jumpLabel: "打开用户与群组", jumpAction: openUsersGroupsPane, to: stack)

        addCard(symbol: "arrow.clockwise", title: "第三步：重启验证",
                body: "重启一次，直接落到桌面、没停在登录界面，就成了。以后改了开机密码，系统会自动更新本机的密码副本，不用重做。",
                to: stack)

        addCard(symbol: "arrow.uturn.backward", title: "想取消",
                body: "回到「用户与群组」，把「自动以此身份登录」菜单选成「关闭」即可；需要的话再把 FileVault 重新打开。",
                jumpLabel: "打开用户与群组", jumpAction: openUsersGroupsPane, to: stack)

        let version = NSTextField(labelWithString: padLinkVersionText())
        version.font = NSFont.systemFont(ofSize: 11)
        version.textColor = .tertiaryLabelColor
        stack.addArrangedSubview(version)

        let documentWidth: CGFloat = 460
        let document = FlippedView(frame: NSRect(x: 0, y: 0, width: documentWidth, height: 560))
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor)
        ])
        stack.layoutSubtreeIfNeeded()
        let contentHeight = max(stack.fittingSize.height, 320)
        document.frame = NSRect(x: 0, y: 0, width: documentWidth, height: contentHeight)

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: documentWidth, height: 620))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = document
        scroll.autoresizingMask = [.width, .height]
        window.contentView = scroll
        window.setContentSize(NSSize(width: documentWidth, height: min(contentHeight, 620)))
    }

    private func refresh() {
        guard window?.isVisible == true else { return }
        let vaultOn = AutoLogin.fileVaultOn
        // FileVault 刚从「开」变「关」：把被系统设置遮住的说明窗拉回前台并激活 App
        if !vaultOn && wasFileVaultOn {
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        wasFileVaultOn = vaultOn
        statusLabel?.stringValue = "当前状态：" + AutoLogin.statusText
    }
}

// MARK: - 退出确认窗（无头模式专用）

/// 无头模式下点「退出」的确认窗：走设置窗口同一套卡片样式。
/// 与系统 NSAlert 的关键区别：**点窗口外、按 Esc、点右上角红点，都等于「继续用」**，
/// 不会把人困在「锁屏 / 真退出」二选一里（用户实测提过：有时只是想把这个窗口关掉）。
final class QuitConfirmPanel: NSPanel {
    var onCancel: (() -> Void)?
    /// 系统把 Esc 交给窗口处理；NSAlert 那套不设键位就按不动，这里显式接住
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

final class QuitConfirmController: NSWindowController, NSWindowDelegate {

    private var onLock: (() -> Void)?
    private var onQuit: (() -> Void)?
    private var onClose: (() -> Void)?
    /// 已经做出选择（锁屏 / 退出 / 取消），避免关窗时再走一遍取消逻辑
    private var resolved = false
    /// 窗口是否真的拿到过焦点（没拿到过就不能把「App 失活」当成点外面）
    private var sawActive = false
    private var activeObserver: NSObjectProtocol?

    convenience init(onLock: @escaping () -> Void,
                     onQuit: @escaping () -> Void,
                     onClose: @escaping () -> Void) {
        let panel = QuitConfirmPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 178),
                                     styleMask: [.titled, .closable],
                                     backing: .buffered,
                                     defer: false)
        panel.title = "退出 PadLink"
        centerOnMouseScreen(panel)
        panel.isReleasedWhenClosed = false
        self.init(window: panel)
        self.onLock = onLock
        self.onQuit = onQuit
        self.onClose = onClose
        panel.delegate = self
        panel.onCancel = { [weak self] in self?.finish("继续用（按 Esc）", then: nil) }
        buildUI()
        // 无头时本 App 是「辅助型」进程，窗口失焦的 delegate 不一定每次都来；
        // 再挂一层「App 整体失活」＝ 用户点到别的 App 去了，同样算取消。
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, !self.resolved, self.sawActive else { return }
            self.finish("继续用（点窗口外）", then: nil)
        }
    }

    private func buildUI() {
        guard let window = window else { return }
        let width: CGFloat = 412

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 16, right: 24)

        let title = NSTextField(labelWithString: "退出会让画面立刻消失")
        title.font = NSFont.systemFont(ofSize: 17, weight: .semibold)
        stack.addArrangedSubview(title)
        stack.setCustomSpacing(10, after: title)

        let body = NSTextField(wrappingLabelWithString: "现在 iPad 是唯一可见屏，退出后就没地方看画面了。\n想离开一会儿用「锁屏」；只想关掉这个窗口，点窗口外或按 Esc 就算取消。")
        body.font = NSFont.systemFont(ofSize: 12)
        body.textColor = .secondaryLabelColor
        body.maximumNumberOfLines = 0
        body.preferredMaxLayoutWidth = width
        body.widthAnchor.constraint(equalToConstant: width).isActive = true
        stack.addArrangedSubview(body)
        stack.setCustomSpacing(18, after: body)

        let continueBtn = NSButton(title: "继续用", target: self, action: #selector(tappedContinue))
        continueBtn.keyEquivalent = "\u{1b}"        // Esc 同样算「继续用」
        let quitBtn = NSButton(title: "仍要退出", target: self, action: #selector(tappedQuit))
        let lockBtn = NSButton(title: "锁屏", target: self, action: #selector(tappedLock))
        lockBtn.keyEquivalent = "\r"                 // 默认按钮：误按回车最坏是黑屏，能解锁回来

        // 三个按钮等宽、等距、整行居中：左右留白一样多，看起来才不歪
        for btn in [continueBtn, quitBtn, lockBtn] {
            btn.bezelStyle = .rounded
            btn.controlSize = .large
            btn.widthAnchor.constraint(equalToConstant: 104).isActive = true
            btn.setContentHuggingPriority(.required, for: .horizontal)
        }

        let buttons = NSStackView(views: [continueBtn, quitBtn, lockBtn])
        buttons.orientation = .horizontal
        buttons.spacing = 12
        buttons.alignment = .centerY
        buttons.translatesAutoresizingMaskIntoConstraints = false

        // 外面套一层与卡片同宽的行容器，把三个按钮在整行里居中（左右留白相等）
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(buttons)
        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalToConstant: width),
            row.heightAnchor.constraint(equalTo: buttons.heightAnchor),
            buttons.centerXAnchor.constraint(equalTo: row.centerXAnchor),
            buttons.topAnchor.constraint(equalTo: row.topAnchor),
            buttons.bottomAnchor.constraint(equalTo: row.bottomAnchor)
        ])
        stack.addArrangedSubview(row)

        stack.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor)
        ])
        window.contentView = container
    }

    /// 显示：先激活 App 再让窗口拿到键盘焦点，否则点一下别处就会立刻失焦
    func present() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    @objc private func tappedContinue() { finish("继续用", then: nil) }
    @objc private func tappedQuit() { finish("仍要退出", then: onQuit) }
    @objc private func tappedLock() { finish("锁屏", then: onLock) }

    /// 收尾：先标记已决，再关窗，最后才回调，避免 windowWillClose 又触发一次取消
    private func finish(_ choice: String, then action: (() -> Void)?) {
        guard !resolved else { return }
        resolved = true
        log("退出确认：\(choice)")
        window?.close()
        action?()
    }

    func windowDidBecomeKey(_ notification: Notification) { sawActive = true }

    /// 点窗口外（窗口失去键盘焦点）＝ 取消，不退出、不锁屏
    func windowDidResignKey(_ notification: Notification) {
        guard !resolved else { return }
        finish("继续用（点窗口外）", then: nil)
    }

    func windowWillClose(_ notification: Notification) {
        if let o = activeObserver { NotificationCenter.default.removeObserver(o); activeObserver = nil }
        // 这里不要在窗口自己的回调里把 controller 释放掉，排到下一轮主循环再清引用
        let onClose = onClose
        DispatchQueue.main.async { onClose?() }
    }
}

// MARK: - 设置窗口

/// 设置窗左侧分区栏的一条：选中时白底 + 左侧蓝竖条，点按触发跳转
private final class RailItemView: NSView {
    private let bg = NSView()
    private let accent = NSView()
    private let label = NSTextField(labelWithString: "")
    var onSelect: (() -> Void)?
    var active = false { didSet { render() } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 8
        bg.translatesAutoresizingMaskIntoConstraints = false
        accent.wantsLayer = true
        accent.layer?.cornerRadius = 2
        accent.translatesAutoresizingMaskIntoConstraints = false
        label.isBezeled = false
        label.drawsBackground = false
        label.isEditable = false
        label.isSelectable = false
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bg)
        addSubview(accent)
        addSubview(label)
        NSLayoutConstraint.activate([
            bg.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            bg.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            bg.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            bg.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            accent.leadingAnchor.constraint(equalTo: bg.leadingAnchor),
            accent.centerYAnchor.constraint(equalTo: bg.centerYAnchor),
            accent.widthAnchor.constraint(equalToConstant: 3),
            accent.heightAnchor.constraint(equalToConstant: 18),
            label.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: 14),
            label.centerYAnchor.constraint(equalTo: bg.centerYAnchor),
            label.trailingAnchor.constraint(equalTo: bg.trailingAnchor, constant: -8)
        ])
        render()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(title: String, active: Bool) {
        label.stringValue = title
        self.active = active
        render()
    }

    override func mouseDown(with event: NSEvent) {
        onSelect?()
    }

    // 外观切换（浅色/深色）后重取背景色：layer.backgroundColor 只快照一次，不跟着外观变
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        render()
    }

    override func viewWillDraw() {
        super.viewWillDraw()
        render()
    }

    private func render() {
        accent.isHidden = !active
        accent.layer?.backgroundColor = NSColor.systemBlue.cgColor
        // 选中态底色必须按外观返回显式静态色：命名动态色的 cgColor 是不可随外观刷新的快照，
        // 深色下会被快照成白色，导致白块上白字看不清。
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        bg.layer?.backgroundColor = active
            ? (dark ? NSColor(white: 0.22, alpha: 1.0).cgColor : NSColor.white.cgColor)
            : NSColor.clear.cgColor
        label.textColor = active ? NSColor.labelColor : NSColor.secondaryLabelColor
        label.font = active ? NSFont.systemFont(ofSize: 15, weight: .semibold) : NSFont.systemFont(ofSize: 15)
    }
}

/// 左栏顶部品牌标识行：可点，点击回到内容最顶部；手型光标提示可交互。
private final class BrandHeaderView: NSStackView {
    var onTap: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        onTap?()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }
}

final class SettingsWindowController: NSWindowController {

    /// 设置窗左侧分区栏的顺序与标题
    private enum SettingsSection: String, CaseIterable {
        case connect = "连接"
        case display = "显示"
        case lock = "锁屏"
        case startup = "启动与权限"
        case shortcuts = "快捷键"
        case uninstall = "卸载"
        case about = "关于"

        /// 分区悬停提示：左栏项与右侧分区标题共用
        var tip: String {
            switch self {
            case .connect: "iPad 怎么连、断了怎么重连，以及拔线后用有线还是无线。"
            case .display: "虚拟屏的分辨率、缩放，以及打开系统显示器设置排列屏幕。"
            case .lock: "触发角锁屏、快捷键解锁、拔线自动锁等锁屏相关选项。"
            case .startup: "开机自启、开机自动登录与辅助功能权限。"
            case .shortcuts: "为连接、断开、锁屏等动作设置自定义组合键。"
            case .uninstall: "彻底删除 PadLink 及全部记录，操作不可撤销。"
            case .about: "版本号、更新日志、许可证、检查更新与诊断报告。"
            }
        }
    }

    private var sectionHeads: [SettingsSection: NSTextField] = [:]
    private var railItems: [SettingsSection: RailItemView] = [:]
    private var selectedSection: SettingsSection = .connect
    private var jumpingSection = false
    private weak var settingsScroll: NSScrollView?
    private var contentStack: NSStackView?
    private var contentDocument: FlippedView?
    private var scrollObservation: NSKeyValueObservation?
    private var followTimer: Timer?

    private let nameField = NSTextField(string: "")
    private let nameSyncRow = NSStackView()
    private let nameSyncHint = NSTextField(wrappingLabelWithString: "")
    private let nameSyncButton = NSButton(title: "同步", target: nil, action: nil)
    /// 说明类文字：允许换行，避免被单行截断
    private func makeHint(_ text: String, size: CGFloat = 11) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = NSFont.systemFont(ofSize: size)
        label.textColor = .secondaryLabelColor
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return label
    }

    /// 一组设置之间的一条细线 + 一行小标题，把长列表切成几块
    @discardableResult
    private func addSection(_ title: String, to stack: NSStackView) -> NSTextField {
        let sep = NSBox()
        sep.boxType = .separator
        sep.widthAnchor.constraint(equalToConstant: 364).isActive = true
        stack.addArrangedSubview(sep)
        stack.setCustomSpacing(18, after: sep)

        let head = NSTextField(labelWithString: title)
        head.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        head.textColor = .labelColor
        stack.addArrangedSubview(head)
        stack.setCustomSpacing(6, after: head)
        return head
    }

    /// 带导航注册的分区：标题视图同时登记到左侧分区栏，供跟随高亮与点击跳转
    @discardableResult
    private func addSection(_ title: String, section: SettingsSection, to stack: NSStackView) -> NSTextField {
        let head = addSection(title, to: stack)
        head.toolTip = section.tip
        sectionHeads[section] = head
        return head
    }

    /// 不带状态点的 App 图标（左栏品牌标识用），缺失时退回系统 ipad 符号。
    private func appIconImage(side: CGFloat) -> NSImage? {
        guard let path = Bundle.main.path(forResource: "AppIcon", ofType: "icns"),
              let base = NSImage(contentsOfFile: path) else {
            return NSImage(systemSymbolName: "ipad", accessibilityDescription: "PadLink 图标")
        }
        let image = NSImage(size: NSSize(width: side, height: side))
        image.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        base.draw(in: NSRect(x: 0, y: 0, width: side, height: side),
                  from: NSRect(x: 0, y: 0, width: base.size.width, height: base.size.height),
                  operation: .sourceOver,
                  fraction: 1.0)
        image.unlockFocus()
        return image
    }

    // MARK: 关于区动作

    @objc private func uninstallPadLink() {
        let targets = PadLinkUninstaller.targetsThatExist(home: PadLinkUninstaller.home)
        let alert = NSAlert()
        alert.messageText = "卸载 PadLink，并清掉所有记录？"
        alert.informativeText = "会删掉 App 本体，以及现有 \(targets.count) 处数据：\n"
            + targets.map { "· \($0.note)" }.joined(separator: "\n")
            + "\n\n外加自启项与系统授权记录。删完这台 Mac 就像从没装过 PadLink，不能撤销。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "取消")
        let confirm = alert.addButton(withTitle: "卸载")
        confirm.hasDestructiveAction = true
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return }

        // 登录项先撤：不然系统里会留一条指向已删 App 的启动项
        do {
            try SMAppService.mainApp.unregister()
        } catch {
            log("撤登录项失败（继续卸载）：\(error.localizedDescription)")
        }

        guard PadLinkUninstaller.scheduleRemoval() else {
            let fail = NSAlert()
            fail.messageText = "没能启动卸载脚本"
            fail.informativeText = "手动删掉 /Applications/PadLink.app，再把 ~/Library/Application Support/PadLink 一起删掉即可。"
            fail.runModal()
            return
        }
        // 脚本等本进程退出后才动手，所以这里直接退
        NSApp.terminate(nil)
    }

    private static let repositoryURL = URL(string: "https://github.com/Aiviokoo/PadLink")!

    @objc private func openRepository() {
        NSWorkspace.shared.open(Self.repositoryURL)
    }

    @objc private func openChangelog() {
        NSWorkspace.shared.open(Self.repositoryURL.appendingPathComponent("releases"))
    }

    @objc private func openLicense() {
        // 许可证全文随包分发（打包时拷入 Resources/LICENSE.txt），打开不联网；
        // 万一资源缺失才回退到仓库里的 LICENSE。
        if let bundled = Bundle.main.url(forResource: "LICENSE", withExtension: "txt") {
            NSWorkspace.shared.open(bundled)
        } else {
            NSWorkspace.shared.open(Self.repositoryURL.appendingPathComponent("blob/main/LICENSE"))
        }
    }

    @objc private func openPrivacy() {
        // 隐私说明随包分发（Resources/PRIVACY.txt），打开不联网；
        // 资源缺失时回退到仓库里的 PRIVACY.md。
        if let bundled = Bundle.main.url(forResource: "PRIVACY", withExtension: "txt") {
            NSWorkspace.shared.open(bundled)
        } else {
            NSWorkspace.shared.open(Self.repositoryURL.appendingPathComponent("blob/main/PRIVACY.md"))
        }
    }

    private var updateCheckInFlight = false
    private var updateInstallInFlight = false

    @objc private func checkForUpdate() {
        guard !updateCheckInFlight, !updateInstallInFlight else { return }
        updateCheckInFlight = true
        PadLinkUpdater.check { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.updateCheckInFlight = false
                switch result {
                case .failure(let error):
                    self.presentUpdateFailure(error.localizedDescription)
                case .success(nil):
                    self.presentUpdateAlert(title: "还没有可下载的新版本",
                                            message: "GitHub 上还没有发布 Release；可以点「更新日志」查看提交记录。",
                                            primary: nil)
                case .success(let release?):
                    if PadLinkVersion.newer(release.version, than: kAppVersion) {
                        self.presentUpdateAvailable(release)
                    } else {
                        self.presentUpdateAlert(title: "已是最新版本",
                                                message: "当前 \(kAppVersion)（build \(kAppBuild)），没有更新的发布。",
                                                primary: nil)
                    }
                }
            }
        }
    }

    private func presentUpdateFailure(_ message: String) {
        presentUpdateAlert(title: "检查更新失败", message: message, primary: nil)
    }

    private func presentUpdateAlert(title: String, message: String, primary: (() -> Void)?) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: primary == nil ? "好" : "继续")
        if primary != nil { alert.addButton(withTitle: "稍后") }
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { primary?() }
    }

    private func presentUpdateAvailable(_ release: PadLinkRelease) {
        let alert = NSAlert()
        alert.messageText = "发现新版本 \(release.tag)"
        if release.downloadURL != nil {
            alert.informativeText = "当前 \(kAppVersion)（build \(kAppBuild)），最新是 \(release.tag)。点「下载并安装」会直接下载、校验并在退出后替换为新版，设置和授权都保留。"
            alert.addButton(withTitle: "下载并安装")
            alert.addButton(withTitle: "稍后")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn {
                beginUpdateInstall(release)
            }
        } else {
            alert.informativeText = "当前 \(kAppVersion)（build \(kAppBuild)），最新是 \(release.tag)。这个发布里没有 zip 安装包，只能去发布页手动下载。"
            alert.addButton(withTitle: "打开发布页")
            alert.addButton(withTitle: "稍后")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(Self.repositoryURL.appendingPathComponent("releases"))
            }
        }
    }

    /// 下载期间用一个只有「取消」的进度框；下载完成后由回调关闭，失败则弹错误。
    private func beginUpdateInstall(_ release: PadLinkRelease) {
        guard !updateInstallInFlight else { return }
        updateInstallInFlight = true

        let alert = NSAlert()
        alert.messageText = "正在下载 \(release.version)"
        alert.informativeText = "下载完成后 PadLink 会自动退出，替换为新版再打开。"
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.frame = NSRect(x: 0, y: 0, width: 24, height: 24)
        spinner.startAnimation(nil)
        alert.accessoryView = spinner
        alert.addButton(withTitle: "取消")

        var modalRunning = false
        var cancelled = false
        var prepared: URL?
        var failure: Error?

        // 下载必须在进入模态循环之前启动：模态 runloop 不会执行 DispatchQueue.main 上排队的任务，
        // 之前用 asyncAfter 启动下载，结果进度框一直转圈、下载根本没开始。
        modalRunning = true
        PadLinkUpdater.downloadAndPrepare(release) { result in
            // 用 commonModes 把结果投回主 runloop，模态循环也能收到
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                if cancelled {
                    if case .success(let url) = result {
                        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                    }
                    return
                }
                switch result {
                case .success(let url): prepared = url
                case .failure(let error): failure = error
                }
                if modalRunning {
                    NSApp.stopModal(withCode: NSApplication.ModalResponse(rawValue: 1001))
                }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }

        let response = alert.runModal()
        modalRunning = false
        if response == .alertFirstButtonReturn || response == .cancel {
            cancelled = true
            updateInstallInFlight = false
            return
        }
        if let failure = failure {
            updateInstallInFlight = false
            presentUpdateFailure(failure.localizedDescription)
            return
        }
        guard let prepared = prepared else {
            updateInstallInFlight = false
            presentUpdateFailure("下载没有完成，稍后再试。")
            return
        }
        if PadLinkUpdater.scheduleApply(stagedApp: prepared) {
            log("开始更新到 \(release.version)：已安排替换脚本，准备退出")
            NSApp.terminate(nil)
        } else {
            updateInstallInFlight = false
            presentUpdateFailure("这个位置没法自动替换（比如还在 dmg 里运行）。请先把 PadLink 拖进「应用程序」，再试一次。")
        }
    }
    private let autoConnectBox = NSButton(checkboxWithTitle: "插线自动连", target: nil, action: nil)
    private let wifiBox = NSButton(checkboxWithTitle: "无线自动连", target: nil, action: nil)
    private let headlessWiFiBox = NSButton(checkboxWithTitle: "无外接屏·拔线用无线", target: nil, action: nil)
    private let keepWiFiBox = NSButton(checkboxWithTitle: "有外接屏·拔线用无线", target: nil, action: nil)
    private let headlessMacBookBox = NSButton(checkboxWithTitle: "无头 MacBook 模式", target: nil, action: nil)
    private let reconnectBox = NSButton(checkboxWithTitle: "意外断开自动连", target: nil, action: nil)
    private let preventSleepBox = NSButton(checkboxWithTitle: "防止息屏", target: nil, action: nil)
    private let hotCornerBox = NSButton(checkboxWithTitle: "触发角锁屏", target: nil, action: nil)
    private let quickUnlockBox = NSButton(checkboxWithTitle: "快捷键直接解锁", target: nil, action: nil)
    private let autoLockOnDisconnectBox = NSButton(checkboxWithTitle: "单屏拔线自动锁", target: nil, action: nil)
    private let skipDisconnectConfirmBox = NSButton(checkboxWithTitle: "断连不再确认", target: nil, action: nil)
    private let widthField = NSTextField(string: "")
    private let heightField = NSTextField(string: "")
    private let cornerPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    private let resolutionPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    private let loginBox = NSButton(checkboxWithTitle: "开机自动启动", target: nil, action: nil)
    private let loginHintLabel = NSTextField(wrappingLabelWithString: "")
    /// 多 iPad 是可选模块：开关放在设置里，菜单项只在启用后出现。
    private let multiIPadBox = NSButton(checkboxWithTitle: "启用多 iPad 管理", target: nil, action: nil)
    private let multiIPadButton = NSButton(title: "管理…", target: nil, action: nil)
    private let permissionButton = NSButton(title: "检查辅助功能权限", target: nil, action: nil)
    private let autoLoginStatus = NSTextField(labelWithString: "")
    private var autoLoginWindow: AutoLoginWindowController?
    private var onExportDiagnostics: (() -> Void)?
    private var onShowOnboarding: (() -> Void)?
    /// 「使用说明」入口：交给主控制器打开使用说明窗
    var onOpenHelp: (() -> Void)?
    /// 设置保存后把最终 iPad 名称回传给主控制器，清掉“USB 临时连过哪台”的旧状态
    var onSettingsSaved: ((String) -> Void)?
    /// 设置里的「管理…」入口和多 iPad 开关，交给主控制器执行，避免两套状态各改各的
    var onOpenMultiIPad: (() -> Void)?
    var onMultiIPadEnabledChanged: ((Bool) -> Void)?
    private var saveDebounce: Timer?
    private var isLoadingValues = false
    private var shortcutRecorders: [ShortcutAction: ShortcutRecorderButton] = [:]
    private var shortcutDrafts: [ShortcutAction: String] = [:]
    private var loginStateObserver: NSObjectProtocol?
    private var loginPollTimer: Timer?
    /// 上一次真正下发给系统的勾选值（用来判断用户这次是否改了勾）
    private var loginAppliedDesired = false

    convenience init(onExportDiagnostics: (() -> Void)?, onShowOnboarding: (() -> Void)?) {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 500, height: 620),
                            styleMask: [.titled, .closable],
                            backing: .buffered,
                            defer: false)
        panel.title = "PadLink 设置"
        centerOnMouseScreen(panel)
        panel.isReleasedWhenClosed = false
        self.init(window: panel)
        panel.delegate = self
        self.onExportDiagnostics = onExportDiagnostics
        self.onShowOnboarding = onShowOnboarding
        buildUI()
        loadValues()
        // 登录项被别处改掉（菜单一键修复、系统设置里关掉）时，已打开的设置窗也要跟着变
        loginStateObserver = NotificationCenter.default.addObserver(forName: .loginItemStateChanged, object: nil, queue: .main) { [weak self] _ in
            self?.refreshLoginRow()
        }
        // 兜底：窗口开着时每 3 秒对一次真实状态，别处（系统设置、命令行）改了也能跟上
        loginPollTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            guard let self, self.window?.isVisible == true else { return }
            self.refreshLoginRow()
        }
        // 跟随高亮：CLT SDK 没暴露滚动视图代理，轮询可视区位置兜底，保证滚轮滚动时左栏实时跟上
        followTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
            guard let self, self.window?.isVisible == true else { return }
            self.updateActiveSectionFromScroll()
        }
    }

    deinit {
        loginPollTimer?.invalidate()
        followTimer?.invalidate()
        if let observer = loginStateObserver { NotificationCenter.default.removeObserver(observer) }
    }

    private func buildUI() {
        guard let window = window else { return }
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)

        // 标题栏已显示「PadLink 设置」，窗内不再重复大标题；头部按主标语 + 副标题两级排列
        let headline = NSTextField(labelWithString: "iPad 可以成为 Mac mini 的便携显示器")
        headline.font = NSFont.systemFont(ofSize: 16, weight: .semibold)
        stack.addArrangedSubview(headline)

        let slogan = NSTextField(wrappingLabelWithString: "没有外接屏时，iPad 也能作为 Mac mini 的唯一显示器。")
        slogan.font = NSFont.systemFont(ofSize: 11)
        slogan.textColor = .secondaryLabelColor
        slogan.maximumNumberOfLines = 0
        slogan.lineBreakMode = .byWordWrapping
        stack.addArrangedSubview(slogan)

        let nameRow = NSStackView()
        nameRow.orientation = .horizontal
        nameRow.spacing = 10
        let nameLabel = NSTextField(labelWithString: "iPad 名称：")
        nameLabel.alignment = .right
        nameLabel.widthAnchor.constraint(equalToConstant: 80).isActive = true
        let nameHint = "填 iPad 在「设置 > 通用 > 关于本机」里的名称。USB 插任意一台会自己连；Wi-Fi 和手动连接靠名字认设备。只有一台可以不改，多台苹果设备时请填成一致。"
        nameLabel.toolTip = nameHint
        nameField.toolTip = nameHint
        nameField.placeholderString = "iPad"
        nameField.widthAnchor.constraint(equalToConstant: 200).isActive = true
        nameRow.addArrangedSubview(nameLabel)
        nameRow.addArrangedSubview(nameField)
        stack.addArrangedSubview(nameRow)

        // 检测到唯一一台 iPad、但当前名字对不上时，只给“同步”按钮；不自动改
        nameSyncRow.orientation = .horizontal
        nameSyncRow.alignment = .centerY
        nameSyncRow.spacing = 8
        nameSyncRow.isHidden = true
        nameSyncHint.font = NSFont.systemFont(ofSize: 11)
        nameSyncHint.textColor = .secondaryLabelColor
        nameSyncHint.maximumNumberOfLines = 0
        nameSyncHint.lineBreakMode = .byWordWrapping
        nameSyncHint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameSyncButton.bezelStyle = .rounded
        nameSyncButton.controlSize = .small
        nameSyncButton.toolTip = "把检测到的 iPad 名称自动填进来。"
        nameSyncButton.target = self
        nameSyncButton.action = #selector(syncIPadName)
        nameSyncRow.addArrangedSubview(nameSyncHint)
        nameSyncRow.addArrangedSubview(nameSyncButton)
        stack.addArrangedSubview(nameSyncRow)

        stack.setCustomSpacing(20, after: nameSyncRow)

        addSection("连接", section: .connect, to: stack)
        // 先“怎么连”，再“断了怎么维护”，最后两个拔线策略并排；只影响阅读顺序，不影响逻辑。
        autoConnectBox.toolTip = "iPad 插着 USB 线就自动发起随航，开机时已插着也算。"
        wifiBox.toolTip = "没插线时，在 Wi-Fi 里发现 iPad 也自动尝试连接。"
        reconnectBox.toolTip = "连接被意外拆掉后自动重连，最多试 6 次，失败先停。"
        preventSleepBox.toolTip = "连接期间阻止显示器睡眠。"
        stack.addArrangedSubview(autoConnectBox)
        stack.addArrangedSubview(wifiBox)
        stack.addArrangedSubview(reconnectBox)
        stack.addArrangedSubview(preventSleepBox)
        headlessWiFiBox.toolTip = "默认关：拔线会先短暂回连一次，收掉 iPad 的「失去连接」提示，再自动断开；刚开机第一次拔线也一样。勾上则拔线后继续用 Wi-Fi。"
        stack.addArrangedSubview(headlessWiFiBox)
        // 不常用、也不建议开的那项放最后，别让默认关闭的选项挤在常用项中间
        keepWiFiBox.toolTip = "接了外接屏时，拔掉线也不断开、继续用 Wi-Fi；不勾则拔线即断开，只留外接屏。"
        stack.addArrangedSubview(keepWiFiBox)
        // 内屏损坏/不亮的 MacBook：系统仍枚举内置屏，iPad 默认被当副屏；
        // 勾上后强制 iPad 当主屏，其余显示器镜像 iPad。正常有可用外接屏时不用开。
        headlessMacBookBox.toolTip = "内屏损坏、不亮的 MacBook 才需要开：开机自动连 iPad，插着线走有线、没线走无线；连上后把 iPad 挪到原点当主屏，内置屏/外接屏都镜像 iPad。屏幕正常的 Mac 保持关闭即可。"
        stack.addArrangedSubview(headlessMacBookBox)

        // 多 iPad 是少数人的可选模块：开关和入口都放设置里，未启用时菜单不出现。
        let multiRow = NSStackView()
        multiRow.orientation = .horizontal
        multiRow.spacing = 10
        multiIPadBox.toolTip = "管理多台 iPad 时打开；只有一台 iPad 不用开。开启后菜单才出现「多 iPad 管理…」。"
        multiIPadBox.target = self
        multiIPadBox.action = #selector(multiIPadToggled)
        multiIPadButton.target = self
        multiIPadButton.action = #selector(openMultiIPadManager)
        multiIPadButton.bezelStyle = .rounded
        multiIPadButton.font = NSFont.systemFont(ofSize: 11)
        multiIPadButton.toolTip = "打开多台 iPad 的管理面板。"
        multiRow.addArrangedSubview(multiIPadBox)
        multiRow.addArrangedSubview(multiIPadButton)
        stack.addArrangedSubview(multiRow)
        stack.setCustomSpacing(16, after: multiRow)

        addSection("显示", section: .display, to: stack)

        let resolutionRow = NSStackView()
        resolutionRow.orientation = .horizontal
        resolutionRow.spacing = 8
        let resolutionLabel = NSTextField(labelWithString: "虚拟屏逻辑分辨率：")
        resolutionLabel.font = NSFont.systemFont(ofSize: 12)
        let resolutionHint = "没有真实屏时自建虚拟屏的大小；有效范围宽 800–5120、高 600–2880，输错会回填当前值。"
        resolutionLabel.toolTip = resolutionHint
        widthField.toolTip = resolutionHint
        heightField.toolTip = resolutionHint
        widthField.widthAnchor.constraint(equalToConstant: 64).isActive = true
        heightField.widthAnchor.constraint(equalToConstant: 64).isActive = true
        resolutionRow.addArrangedSubview(resolutionLabel)
        resolutionRow.addArrangedSubview(widthField)
        resolutionRow.addArrangedSubview(NSTextField(labelWithString: "×"))
        resolutionRow.addArrangedSubview(heightField)
        resolutionRow.addArrangedSubview(NSTextField(labelWithString: "@2x"))
        stack.addArrangedSubview(resolutionRow)

        let presetRow = NSStackView()
        presetRow.orientation = .horizontal
        presetRow.spacing = 10
        let presetLabel = NSTextField(labelWithString: "适配机型：")
        presetLabel.font = NSFont.systemFont(ofSize: 12)
        resolutionPopUp.addItems(withTitles: ResolutionPreset.all.map { $0.title })
        resolutionPopUp.addItem(withTitle: "自定义")
        resolutionPopUp.toolTip = "选一套常见 iPad / 笔记本的逻辑分辨率，远程操控时更易铺满对方屏幕；左侧也可手动填自定义尺寸。"
        resolutionPopUp.widthAnchor.constraint(equalToConstant: 132).isActive = true
        presetRow.addArrangedSubview(presetLabel)
        presetRow.addArrangedSubview(resolutionPopUp)
        stack.addArrangedSubview(presetRow)

        let displayRow = NSStackView()
        displayRow.orientation = .horizontal
        displayRow.spacing = 8
        let displayButton = NSButton(title: "打开系统显示器设置", target: self, action: #selector(openSystemDisplaySettings))
        displayButton.bezelStyle = .rounded
        displayButton.font = NSFont.systemFont(ofSize: 11)
        displayButton.toolTip = "要调整两块屏的左右排列、缩放时，从这里打开系统的显示器设置。"
        displayRow.addArrangedSubview(displayButton)
        displayRow.addArrangedSubview(NSView())
        stack.addArrangedSubview(displayRow)

        stack.setCustomSpacing(14, after: displayRow)

        addSection("锁屏", section: .lock, to: stack)

        hotCornerBox.toolTip = "鼠标停在选定角落约 0.8 秒锁屏，快速扫过不会误触。"
        quickUnlockBox.toolTip = "锁屏时按「锁屏」快捷键直接回桌面、不弹验证；开启后这层锁可被该快捷键绕过。"
        autoLockOnDisconnectBox.toolTip = "无外接屏、iPad 为唯一屏时，手动断开或拔线后自动锁屏；拔线继续用 Wi-Fi 时不锁。"
        skipDisconnectConfirmBox.toolTip = "iPad 是唯一屏时，断开前不再弹确认；注意断开后唯一画面会消失，黑屏后菜单点不到。"

        let cornerRow = NSStackView()
        cornerRow.orientation = .horizontal
        cornerRow.spacing = 10
        cornerPopUp.addItems(withTitles: ["左上角", "右上角", "左下角", "右下角"])
        cornerPopUp.toolTip = "选鼠标停在哪个角落触发锁屏。"
        cornerRow.addArrangedSubview(hotCornerBox)
        cornerRow.addArrangedSubview(cornerPopUp)
        stack.addArrangedSubview(cornerRow)

        let quickRow = NSStackView()
        quickRow.orientation = .horizontal
        quickRow.spacing = 10
        quickRow.addArrangedSubview(quickUnlockBox)
        quickRow.addArrangedSubview(NSView())
        stack.addArrangedSubview(quickRow)

        let autoLockRow = NSStackView()
        autoLockRow.orientation = .horizontal
        autoLockRow.spacing = 10
        autoLockRow.addArrangedSubview(autoLockOnDisconnectBox)
        autoLockRow.addArrangedSubview(NSView())
        stack.addArrangedSubview(autoLockRow)

        let skipConfirmRow = NSStackView()
        skipConfirmRow.orientation = .horizontal
        skipConfirmRow.spacing = 10
        skipConfirmRow.addArrangedSubview(skipDisconnectConfirmBox)
        skipConfirmRow.addArrangedSubview(NSView())
        stack.addArrangedSubview(skipConfirmRow)

        stack.setCustomSpacing(16, after: skipConfirmRow)
        addSection("启动与权限", section: .startup, to: stack)

        loginBox.toolTip = "登录 Mac 后自动启动；取消只影响下次开机，本次运行不受影响。"
        stack.addArrangedSubview(loginBox)

        loginHintLabel.font = NSFont.systemFont(ofSize: 11)
        loginHintLabel.textColor = .secondaryLabelColor
        loginHintLabel.maximumNumberOfLines = 0
        loginHintLabel.lineBreakMode = .byWordWrapping
        loginHintLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        loginHintLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        loginHintLabel.isHidden = true
        stack.addArrangedSubview(loginHintLabel)

        let autoLoginRow = NSStackView()
        autoLoginRow.orientation = .horizontal
        autoLoginRow.spacing = 10
        let autoLoginLabel = NSTextField(labelWithString: "开机自动登录：")
        autoLoginLabel.font = NSFont.systemFont(ofSize: 12)
        autoLoginLabel.widthAnchor.constraint(equalToConstant: 100).isActive = true
        autoLoginStatus.font = NSFont.systemFont(ofSize: 12)
        autoLoginStatus.textColor = .secondaryLabelColor
        autoLoginRow.addArrangedSubview(autoLoginLabel)
        autoLoginRow.addArrangedSubview(autoLoginStatus)
        stack.addArrangedSubview(autoLoginRow)

        let autoLoginButton = NSButton(title: "自动登录步骤", target: self, action: #selector(showAutoLoginSteps))
        autoLoginButton.bezelStyle = .rounded
        autoLoginButton.font = NSFont.systemFont(ofSize: 11)
        autoLoginButton.toolTip = "不建议开启：开机直接进桌面，且要关掉 FileVault、密码副本存在本机可被还原；确实没屏可用时再看做法。"
        stack.addArrangedSubview(autoLoginButton)

        // 忘了第一次怎么配的人，从这里把四步再看一遍
        let onboardButton = NSButton(title: "重新看首次引导", target: self, action: #selector(showOnboardingAgain))
        onboardButton.bezelStyle = .rounded
        onboardButton.font = NSFont.systemFont(ofSize: 11)
        onboardButton.toolTip = "忘了怎么配就点一下，把开机自启、辅助功能、插线三个权限再看一遍。"
        stack.addArrangedSubview(onboardButton)

        stack.setCustomSpacing(14, after: autoLoginButton)

        permissionButton.bezelStyle = .rounded
        permissionButton.font = NSFont.systemFont(ofSize: 11)
        permissionButton.toolTip = "检查辅助功能权限是否已授权；没开则跳到系统设置去开启。"
        permissionButton.target = self
        permissionButton.action = #selector(checkPermission)
        stack.addArrangedSubview(permissionButton)

        let shortcutHead = addSection("快捷键", section: .shortcuts, to: stack)
        shortcutHead.toolTip = "点一下右边按钮，再按想要的组合键；按 Esc 或双击按钮清除。快捷键至少需要 ⌘ / ⌃ / ⌥ 之一。"

        for action in ShortcutAction.allCases {
            let row = NSStackView()
            row.orientation = .horizontal
            row.spacing = 10
            let label = NSTextField(labelWithString: action.title + "：")
            label.font = NSFont.systemFont(ofSize: 12)
            label.widthAnchor.constraint(equalToConstant: 130).isActive = true
            label.toolTip = action.hint
            let recorder = ShortcutRecorderButton(title: "", target: nil, action: nil)
            recorder.bezelStyle = .rounded
            recorder.font = NSFont.systemFont(ofSize: 12)
            recorder.widthAnchor.constraint(equalToConstant: 120).isActive = true
            recorder.toolTip = action.hint
            recorder.onChange = { [weak self] spec in
                self?.shortcutDrafts[action] = spec
                self?.persistSettings(changedAction: action)
            }
            shortcutRecorders[action] = recorder
            row.addArrangedSubview(label)
            row.addArrangedSubview(recorder)
            stack.addArrangedSubview(row)
            stack.setCustomSpacing(6, after: row)
        }

        let resetShortcuts = NSButton(title: "快捷键恢复默认", target: self, action: #selector(resetShortcutsToDefault))
        resetShortcuts.bezelStyle = .rounded
        resetShortcuts.font = NSFont.systemFont(ofSize: 11)
        resetShortcuts.toolTip = "把六个快捷键恢复成默认组合，原本留空的保持留空。"
        stack.addArrangedSubview(resetShortcuts)

        addSection("卸载", section: .uninstall, to: stack)

        // 放到「关于」上面：想删的人一眼能找到，又不会和日常开关混在一起
        let uninstallButton = NSButton(title: "完全卸载 PadLink", target: self, action: #selector(uninstallPadLink))
        uninstallButton.bezelStyle = .rounded
        uninstallButton.font = NSFont.systemFont(ofSize: 11)
        uninstallButton.contentTintColor = .systemRed
        uninstallButton.toolTip = "连同 App 本体、设置、日志诊断报告、缓存、自启项和授权记录一起删除，删完不可撤销；想保留记录先导出诊断报告。"
        stack.addArrangedSubview(uninstallButton)

        stack.setCustomSpacing(16, after: uninstallButton)

        addSection("关于", section: .about, to: stack)

        // 关于区四个入口排成 2×2 等分网格：更新日志/许可证 一行，检查更新/导出诊断报告 一行。
        // 只有「检查更新」会联网，而且只在点击那一刻请求一次 releases/latest；
        // 不做后台静默检查，也不自动下载安装（自签证书走不了 Sparkle 的校验链）。
        let aboutEntries: [(String, Selector, String)] = [
            ("更新日志", #selector(openChangelog), "查看本版本及历史改动记录。"),
            ("许可证", #selector(openLicense), "查看 GPL-3.0 许可证条款。"),
            ("检查更新", #selector(checkForUpdate), "联网检查一次是否有新版本，不做后台静默检查。"),
            ("导出诊断报告", #selector(exportDiagnostics), "连不上时先导出这份报告，含设备识别与最近运行日志。")
        ]
        for row in stride(from: 0, to: aboutEntries.count, by: 2) {
            let rowStack = NSStackView()
            rowStack.orientation = .horizontal
            rowStack.spacing = 8
            rowStack.distribution = .fillEqually
            rowStack.widthAnchor.constraint(equalToConstant: 364).isActive = true
            for entry in aboutEntries[row..<min(row + 2, aboutEntries.count)] {
                let button = NSButton(title: entry.0, target: self, action: entry.1)
                button.bezelStyle = .rounded
                button.font = NSFont.systemFont(ofSize: 11)
                button.toolTip = entry.2
                rowStack.addArrangedSubview(button)
            }
            stack.addArrangedSubview(rowStack)
            stack.setCustomSpacing(12, after: rowStack)
        }

        // 版本号行左侧放版本号，右侧放「隐私说明」入口（方案 A）。
        let versionRow = NSStackView()
        versionRow.orientation = .horizontal
        versionRow.spacing = 8
        versionRow.distribution = .fill
        versionRow.widthAnchor.constraint(equalToConstant: 364).isActive = true

        let versionLabel = NSTextField(labelWithString: padLinkVersionText())
        versionLabel.font = NSFont.systemFont(ofSize: 11)
        versionLabel.textColor = .secondaryLabelColor

        let privacyLink = NSButton(title: "隐私说明", target: self, action: #selector(openPrivacy))
        privacyLink.bezelStyle = .inline
        privacyLink.isBordered = false
        privacyLink.font = NSFont.systemFont(ofSize: 11)
        privacyLink.contentTintColor = .linkColor
        privacyLink.alignment = .right
        privacyLink.toolTip = "查看 PadLink 隐私说明：收集与存储哪些数据、何时联网、各项权限用途。"

        let versionSpacer = NSView()
        versionSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        versionRow.addArrangedSubview(versionLabel)
        versionRow.addArrangedSubview(versionSpacer)
        versionRow.addArrangedSubview(privacyLink)
        stack.addArrangedSubview(versionRow)
        stack.setCustomSpacing(6, after: versionRow)

        // GPLv3 §5(d) 的「适当法律声明」：版权行 + 免责 + 许可提示缺一不可，
        // 分发二进制时不写这些属于不合规，不只是不好看。
        let creditText = "© 2026 Aiviokoo　·　GNU GPL-3.0"
        let credit = NSMutableAttributedString(string: creditText, attributes: [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor
        ])
        let authorRange = (creditText as NSString).range(of: "Aiviokoo")
        if authorRange.location != NSNotFound {
            credit.addAttribute(.link, value: Self.repositoryURL.absoluteString, range: authorRange)
        }
        let creditLabel = NSTextField(labelWithAttributedString: credit)
        creditLabel.isSelectable = true
        creditLabel.allowsEditingTextAttributes = true
        stack.addArrangedSubview(creditLabel)
        stack.setCustomSpacing(4, after: creditLabel)

        let warrantyLabel = makeHint("本软件按「现状」提供，不附带任何担保；完整条款见上方的「许可证」。", size: 11)
        stack.addArrangedSubview(warrantyLabel)
        stack.setCustomSpacing(2, after: warrantyLabel)

        // 商业授权的唯一入口：用户不会去翻 LICENSE，界面得给一句话。
        let contactButton = NSButton(title: "商业使用请联系 Aiviokoo →", target: self, action: #selector(openRepository))
        contactButton.bezelStyle = .inline
        contactButton.isBordered = false
        contactButton.font = NSFont.systemFont(ofSize: 11)
        contactButton.contentTintColor = .linkColor
        contactButton.alignment = .left
        contactButton.toolTip = "商业授权请联系作者 Aiviokoo，点开会跳到 GitHub 主页。"
        stack.addArrangedSubview(contactButton)

        // 「支持开发」赞助面板内嵌到关于分区下方（不进左侧栏）：标题、说明、二维码与小红书入口
        let donateSep = NSBox()
        donateSep.boxType = .separator
        donateSep.widthAnchor.constraint(equalToConstant: 364).isActive = true
        stack.addArrangedSubview(donateSep)
        stack.setCustomSpacing(18, after: donateSep)
        let donatePanel = DonatePanelView(width: 364, qrSide: 132, titleSize: 15)
        stack.addArrangedSubview(donatePanel)
        stack.setCustomSpacing(16, after: donatePanel)

        // 使用说明入口：大字可点打开使用说明窗；下面贴小红书教程入口
        let helpSep = NSBox()
        helpSep.boxType = .separator
        helpSep.widthAnchor.constraint(equalToConstant: 364).isActive = true
        stack.addArrangedSubview(helpSep)
        stack.setCustomSpacing(18, after: helpSep)

        let helpHeading = NSButton(title: "使用说明", target: self, action: #selector(openHelpFromSettings))
        helpHeading.bezelStyle = .inline
        helpHeading.isBordered = false
        helpHeading.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        helpHeading.contentTintColor = .labelColor
        helpHeading.alignment = .left
        helpHeading.toolTip = "打开 PadLink 使用说明"
        stack.addArrangedSubview(helpHeading)
        stack.setCustomSpacing(6, after: helpHeading)

        // 教程/主页入口行：Aiviokoo 链赞助主页，PadLink 教程链教程合集，纯文字链接
        stack.addArrangedSubview(tutorialEntryLabel(fontSize: 11))
        // 底部留白由栈的 edgeInsets.bottom 统一提供，不再额外加高占位视图，避免到底后还多一截可滚余量

        // 改动即保存：勾选框、下拉框选中就写盘；输入框停手 0.4 秒再写
        for box in [autoConnectBox, wifiBox, headlessWiFiBox, keepWiFiBox, headlessMacBookBox, reconnectBox, preventSleepBox, hotCornerBox, quickUnlockBox, autoLockOnDisconnectBox, skipDisconnectConfirmBox, loginBox] {
            box.target = self
            box.action = #selector(controlChanged(_:))
        }
        cornerPopUp.target = self
        cornerPopUp.action = #selector(controlChanged(_:))
        resolutionPopUp.target = self
        resolutionPopUp.action = #selector(controlChanged(_:))
        for field in [nameField, widthField, heightField] {
            field.delegate = self
        }

        // 内容会随功能增加变长，放进可滚动容器，避免底部被窗口裁掉
        let railWidth: CGFloat = 112
        let documentWidth: CGFloat = 404
        let document = FlippedView(frame: NSRect(x: 0, y: 0, width: documentWidth, height: 620))
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor)
        ])
        // 先按定宽布局一遍，让换行标签在真实宽度下量出高度，再据此定文档高度，避免文档比真实内容高出一截
        document.frame = NSRect(x: 0, y: 0, width: documentWidth, height: 620)
        document.layoutSubtreeIfNeeded()
        // 用布局后的真实栈高，而不是 fittingSize（换行标签在定宽前估算会偏低约 30pt）
        let contentHeight = max(stack.frame.height, 620)
        document.frame = NSRect(x: 0, y: 0, width: documentWidth, height: contentHeight)
        contentStack = stack
        contentDocument = document

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: documentWidth, height: 620))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = document
        scroll.autoresizingMask = [.width, .height]

        // 左侧分区栏：跟随滚动高亮，点按跳到对应分区
        let rail = DynamicFillView()
        rail.translatesAutoresizingMaskIntoConstraints = false
        rail.wantsLayer = true
        // 动态侧栏底色：浅色/深色各自跟随，避免深色模式下整条栏仍是浅灰
        rail.fillResolver = { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor(white: 0.16, alpha: 1.0)
                : NSColor(red: 0.961, green: 0.965, blue: 0.973, alpha: 1.0)
        }
        let railStack = NSStackView()
        railStack.orientation = .vertical
        railStack.alignment = .leading
        railStack.spacing = 2
        railStack.translatesAutoresizingMaskIntoConstraints = false
        railStack.edgeInsets = NSEdgeInsets(top: 10, left: 0, bottom: 10, right: 0)
        rail.addSubview(railStack)
        NSLayoutConstraint.activate([
            railStack.leadingAnchor.constraint(equalTo: rail.leadingAnchor),
            railStack.trailingAnchor.constraint(equalTo: rail.trailingAnchor),
            railStack.topAnchor.constraint(equalTo: rail.topAnchor),
            railStack.bottomAnchor.constraint(equalTo: rail.bottomAnchor)
        ])

        // 左栏顶部品牌标识：App 图标 + PadLink 文字；整行可点，回到内容最顶部
        let brandRow = BrandHeaderView()
        brandRow.orientation = .horizontal
        brandRow.alignment = .centerY
        brandRow.spacing = 6
        brandRow.toolTip = "回到顶部"
        brandRow.onTap = { [weak self] in self?.scrollToTop() }
        let brandIcon = NSImageView()
        brandIcon.image = appIconImage(side: 20)
        brandIcon.imageScaling = .scaleProportionallyUpOrDown
        brandIcon.translatesAutoresizingMaskIntoConstraints = false
        brandIcon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        brandIcon.heightAnchor.constraint(equalToConstant: 20).isActive = true
        let brandLabel = NSTextField(labelWithString: "PadLink")
        brandLabel.font = NSFont.systemFont(ofSize: 16, weight: .semibold)
        brandLabel.textColor = .labelColor
        brandRow.addArrangedSubview(brandIcon)
        brandRow.addArrangedSubview(brandLabel)
        railStack.addArrangedSubview(brandRow)
        brandRow.heightAnchor.constraint(equalToConstant: 36).isActive = true
        brandRow.leadingAnchor.constraint(equalTo: rail.leadingAnchor, constant: 8).isActive = true
        railStack.setCustomSpacing(12, after: brandRow)

        for section in SettingsSection.allCases {
            let item = RailItemView()
            item.configure(title: section.rawValue, active: section == selectedSection)
            item.toolTip = section.tip
            item.onSelect = { [weak self] in self?.jumpTo(section) }
            // 先加入层级，再激活跨视图约束；否则锚点没有共同祖先会抛 AutoLayout 异常
            railStack.addArrangedSubview(item)
            item.widthAnchor.constraint(equalTo: railStack.widthAnchor).isActive = true
            item.heightAnchor.constraint(equalToConstant: 44).isActive = true
            railItems[section] = item
        }

        // 根容器：左侧固定分区栏 + 右侧滚动区，用显式约束，避免栈视图把滚动区压没
        // 显式铺一层动态窗口底色：离屏自检位图不经过面板背景绘制，透明根容器会被默认白底盖掉浅色文字
        let root = DynamicFillView()
        root.translatesAutoresizingMaskIntoConstraints = false
        root.wantsLayer = true
        root.fillResolver = { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor(white: 0.118, alpha: 1.0)
                : NSColor(white: 0.947, alpha: 1.0)
        }
        scroll.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(rail)
        root.addSubview(scroll)
        window.contentView = root

        NSLayoutConstraint.activate([
            rail.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            rail.topAnchor.constraint(equalTo: root.topAnchor),
            rail.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            rail.widthAnchor.constraint(equalToConstant: railWidth),
            scroll.leadingAnchor.constraint(equalTo: rail.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: root.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor)
        ])

        settingsScroll = scroll
        // 滚动时 documentView 的 frame.origin 会变，监听它来驱动跟随高亮（CLT SDK 没有暴露滚动视图代理）
        if let doc = scroll.documentView {
            scrollObservation = doc.observe(\.frame, options: [.new]) { [weak self] _, _ in
                self?.updateActiveSectionFromScroll()
            }
        }
        window.setContentSize(NSSize(width: railWidth + documentWidth, height: min(contentHeight, 620)))
    }

    private func refreshRail() {
        for (section, item) in railItems { item.active = section == selectedSection }
    }

    /// 自检：量出内容高度 / 视口高度 / 最后子视图底缘，定位底部多余滚动或截断
    internal func debugLayoutReport() -> String {
        guard let scroll = settingsScroll, let doc = contentDocument,
              let stack = contentStack, let window = window else { return "missing\n" }
        doc.layoutSubtreeIfNeeded()
        stack.layoutSubtreeIfNeeded()
        let last = stack.arrangedSubviews.last
        let lastFrame = last?.convert(last?.bounds ?? .zero, to: doc) ?? .zero
        let fitting = Int(stack.fittingSize.height)
        let stackFrameH = Int(stack.frame.height)
        let docH = Int(doc.frame.height)
        let scrollH = Int(scroll.frame.height)
        let winH = Int(window.frame.height)
        let lastBottom = Int(lastFrame.maxY)
        let trailing = Int(doc.frame.height - lastFrame.maxY)
        var summary = "fitting=\(fitting) stackFrame=\(stackFrameH) doc=\(docH) scroll=\(scrollH) win=\(winH) lastMaxY=\(lastBottom) trailing=\(trailing)\n"
        for (i, v) in stack.arrangedSubviews.enumerated() {
            let f = v.convert(v.bounds, to: doc)
            summary += "  [\(i)] \(String(describing: type(of: v))) top=\(Int(f.minY)) bottom=\(Int(f.maxY)) h=\(Int(f.height))\n"
        }
        return summary
    }

    /// 滚动跟随：以视口顶部为准，最后一个标题在顶部之上的分区为当前段
    private func updateActiveSectionFromScroll() {
        guard let doc = settingsScroll?.documentView, let scroll = settingsScroll, !jumpingSection else { return }
        // 可视区偏移用 documentVisibleRect（文档翻转坐标系），别用 clipView.bounds（坐标系不一致）
        let top = scroll.documentVisibleRect.minY
        var active: SettingsSection = .connect
        for section in SettingsSection.allCases {
            guard let head = sectionHeads[section] else { continue }
            let y = head.convert(head.bounds, to: doc).minY
            // 标题已到视口顶部（或其上方），当前段就是它；上段内容还占着顶部时不提前切下段
            if y <= top + 20 { active = section }
        }
        if active != selectedSection {
            selectedSection = active
            refreshRail()
        }
    }

    /// 点品牌标识：回到内容最顶部，高亮「连接」
    private func scrollToTop() {
        guard let scroll = settingsScroll else { return }
        selectedSection = .connect
        refreshRail()
        jumpingSection = true
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 0))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.jumpingSection = false
        }
    }

    /// 点分区栏：把对应标题顶到内容区上方；跳转期间挂起跟随，避免动画中来回抢高亮
    private func jumpTo(_ section: SettingsSection) {
        guard let doc = settingsScroll?.documentView, let head = sectionHeads[section] else { return }
        selectedSection = section
        refreshRail()
        jumpingSection = true
        let frame = head.convert(head.bounds, to: doc)
        let targetY = max(0, frame.minY - 14)
        settingsScroll?.contentView.scroll(to: CGPoint(x: 0, y: targetY))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.jumpingSection = false
        }
    }

    func loadValues() {
        isLoadingValues = true
        defer { isLoadingValues = false }
        let settings = Store.shared.settings
        nameField.stringValue = settings.ipadName
        refreshNameSync()
        autoConnectBox.state = settings.autoConnect ? .on : .off
        wifiBox.state = settings.autoConnectWiFi ? .on : .off
        headlessWiFiBox.state = settings.headlessWiFiOnUnplug ? .on : .off
        keepWiFiBox.state = settings.keepWiFiOnUnplug ? .on : .off
        headlessMacBookBox.state = settings.headlessMacBookMode ? .on : .off
        multiIPadBox.state = (settings.multiIPad?.enabled == true) ? .on : .off
        multiIPadButton.isEnabled = multiIPadBox.state == .on
        reconnectBox.state = settings.autoReconnect ? .on : .off
        preventSleepBox.state = settings.preventSleep ? .on : .off
        refreshPermissionRow()
        autoLoginStatus.stringValue = AutoLogin.statusText
        hotCornerBox.state = settings.hotCornerEnabled ? .on : .off
        quickUnlockBox.state = settings.quickUnlockByShortcut ? .on : .off
        autoLockOnDisconnectBox.state = settings.autoLockOnDisconnect ? .on : .off
        skipDisconnectConfirmBox.state = settings.skipDisconnectConfirm ? .on : .off
        widthField.stringValue = "\(settings.virtualWidth)"
        heightField.stringValue = "\(settings.virtualHeight)"
        syncResolutionPopUp()
        let corners = ["tl", "tr", "bl", "br"]
        if let index = corners.firstIndex(of: settings.hotCorner) {
            cornerPopUp.selectItem(at: index)
        }
        refreshLoginRow()
        loginAppliedDesired = LoginItem.state != .off

        // 快捷键：没有单独设置过就用默认值；显式解绑（"none"）回显「未设置」
        shortcutDrafts.removeAll()
        for action in ShortcutAction.allCases {
            let stored = settings.shortcuts[action.rawValue]
            let spec: String
            if let stored, stored != shortcutUnboundSpec, !stored.isEmpty {
                spec = stored
            } else if stored == nil {
                spec = action.defaultSpec
            } else {
                spec = ""
            }
            shortcutDrafts[action] = spec
            shortcutRecorders[action]?.update(spec: spec)
        }
    }

    /// 设置页里只做“提示 + 同步按钮”：检测到唯一一台 iPad 且名字对不上时，不自动覆盖
    private func refreshNameSync() {
        guard let actual = SidecarBridge.shared.soleDeviceName() else {
            nameSyncRow.isHidden = true
            return
        }
        let current = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if DeviceName.matches(current, actual) {
            nameSyncRow.isHidden = true
            return
        }
        nameSyncHint.stringValue = "检测到这台 iPad 叫「\(actual)」，当前填的是「\(current.isEmpty ? "空" : current)」"
        nameSyncRow.isHidden = false
    }

    @objc private func syncIPadName() {
        guard let actual = SidecarBridge.shared.soleDeviceName() else { return }
        saveDebounce?.invalidate()
        nameField.stringValue = actual
        persistSettings()
        refreshNameSync()
        log("设置：iPad 名称手动同步为「\(actual)」")
    }

    @objc private func multiIPadToggled() {
        let enabled = multiIPadBox.state == .on
        multiIPadButton.isEnabled = enabled
        onMultiIPadEnabledChanged?(enabled)
    }

    @objc private func openMultiIPadManager() { onOpenMultiIPad?() }

    @objc private func showOnboardingAgain() { onShowOnboarding?() }

    @objc private func openHelpFromSettings() { onOpenHelp?() }

    @objc private func showAutoLoginSteps() {
        if autoLoginWindow == nil { autoLoginWindow = AutoLoginWindowController() }
        if let w = autoLoginWindow?.window { centerOnMouseScreen(w) }
        autoLoginWindow?.showWindow(nil)
        autoLoginWindow?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func resetShortcutsToDefault() {
        for action in ShortcutAction.allCases {
            shortcutDrafts[action] = action.defaultSpec
            shortcutRecorders[action]?.update(spec: action.defaultSpec)
        }
        persistSettings()
    }


    /// 已经给了辅助功能权限，就不再摆一个「检查」按钮占地方
    private func refreshPermissionRow() {
        permissionButton.isHidden = Privacy.accessiblityTrusted
    }

    @objc private func openSystemDisplaySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func exportDiagnostics() {
        onExportDiagnostics?()
    }

    @objc private func checkPermission() {
        let trusted = SidecarBridge.shared.ensureAccessibility(prompt: true)
        let alert = NSAlert()
        alert.messageText = trusted ? "辅助功能权限已就绪" : "尚未获得辅助功能权限"
        alert.informativeText = trusted
            ? "PadLink 现在可以操作系统「显示器」菜单来发起随航。"
            : "请在 系统设置 → 隐私与安全性 → 辅助功能 中勾选 PadLink，然后回到这里点「检查辅助功能权限」。"
        alert.runModal()
    }

    /// 把当前控件状态写回设置：改动即落盘，所以界面上不需要「保存」按钮
    /// - Parameter changedAction: 刚录制的快捷键项，用来查重（撞车就退回原值）
    private func persistSettings(changedAction: ShortcutAction? = nil) {
        guard !isLoadingValues else { return }

        if let changed = changedAction,
           let shortcut = Shortcut.parse(shortcutDrafts[changed] ?? changed.defaultSpec) {
            let signature = "\(shortcut.key)|\(shortcut.modifiers.rawValue)"
            let clash = ShortcutAction.allCases.first { action in
                guard action != changed, let spec = shortcutDrafts[action],
                      let other = Shortcut.parse(spec) else { return false }
                return "\(other.key)|\(other.modifiers.rawValue)" == signature
            }
            if let clash {
                // 撞车就把这项退回原值，别让两件事共用一个组合键
                let saved = Store.shared.settings.shortcuts[changed.rawValue]
                let raw = saved ?? changed.defaultSpec
                let fallback = raw.isEmpty || raw == shortcutUnboundSpec ? "" : raw
                shortcutDrafts[changed] = fallback
                shortcutRecorders[changed]?.update(spec: fallback)
                let alert = NSAlert()
                alert.messageText = "快捷键冲突"
                alert.informativeText = "「\(clash.title)」已经用了 \(shortcut.display)，这次改动没有生效。"
                alert.runModal()
                return
            }
        }

        let corners = ["tl", "tr", "bl", "br"]
        let corner = corners[max(cornerPopUp.indexOfSelectedItem, 0)]
        let preset = selectedPreset()
        let name = nameField.stringValue.trimmingCharacters(in: .whitespaces)
        let resolvedName = name.isEmpty ? "iPad" : name
        let previousName = Store.shared.settings.ipadName
        // 已保存的绑定先在 mutate 外取快照；闭包内部不能再回读 Store.settings，
        // 否则和 mutate 对 settingsStorage 的独占访问打架，触发 Swift 独占访问冲突崩溃。
        let savedShortcuts = Store.shared.settings.shortcuts
        Store.shared.mutate { settings in
            settings.ipadName = resolvedName
            settings.autoConnect = autoConnectBox.state == .on
            settings.autoConnectWiFi = wifiBox.state == .on
            settings.headlessWiFiOnUnplug = headlessWiFiBox.state == .on
            settings.keepWiFiOnUnplug = keepWiFiBox.state == .on
            settings.headlessMacBookMode = headlessMacBookBox.state == .on
            settings.autoReconnect = reconnectBox.state == .on
            settings.preventSleep = preventSleepBox.state == .on
            settings.hotCornerEnabled = hotCornerBox.state == .on
            settings.quickUnlockByShortcut = quickUnlockBox.state == .on
            settings.autoLockOnDisconnect = autoLockOnDisconnectBox.state == .on
            settings.skipDisconnectConfirm = skipDisconnectConfirmBox.state == .on
            settings.hotCorner = corner
            // 手填尺寸只在 800…5120 / 600…2880 之间生效：太小画不出可用桌面，太大把虚拟屏撑坏；
            // 选了机型预设（如 iPhone 竖屏窄宽）则按预设原样写入，不套手动输入闸门。
            settings.virtualWidth = preset?.width ?? validSize(widthField.stringValue, low: 800, high: 5120, fallback: settings.virtualWidth)
            settings.virtualHeight = preset?.height ?? validSize(heightField.stringValue, low: 600, high: 2880, fallback: settings.virtualHeight)
            var shortcutMap: [String: String] = [:]
            for action in ShortcutAction.allCases {
                // 草稿缺失（某次落盘早于界面加载等）时，先保留已保存的绑定，
                // 不能直接退回默认空值，否则已录好的快捷键会被静默清掉。
                let draft = shortcutDrafts[action]
                let raw = draft ?? savedShortcuts[action.rawValue] ?? action.defaultSpec
                // 空串＝用户显式解绑，落成 unbound 标记，别让读回时又回退默认
                shortcutMap[action.rawValue] = raw.isEmpty ? shortcutUnboundSpec : raw
            }
            settings.shortcuts = shortcutMap
        }

        // 登录项跟着勾选走：跟「上次真正下发的值」比，而不是跟系统是否已启用比，
        // 否则待批准/被系统关掉时取消勾选不会注销
        let desiredLogin = loginBox.state == .on
        if desiredLogin != loginAppliedDesired, let message = LoginItem.set(desiredLogin) {
            log("登录项设置未生效：\(message)")
        }
        loginAppliedDesired = desiredLogin

        // 超范围或乱输的值不留在框里装样子，保存后把真实生效的尺寸写回去
        syncResolutionFields()
        // 只有名字真的改了才通知主控制器；切其它开关不该把 USB 临时连过的那台清掉
        if resolvedName != previousName {
            onSettingsSaved?(resolvedName)
        }
    }

    /// 宽高统一收口：解析不出来、或超出 800…5120 / 600…2880，都维持原值不生效
    private func validSize(_ text: String, low: Int, high: Int, fallback: Int) -> Int {
        guard let raw = Int(text.trimmingCharacters(in: .whitespaces)), raw >= low, raw <= high else { return fallback }
        return raw
    }

    private func syncResolutionFields() {
        let live = Store.shared.settings
        widthField.stringValue = "\(live.virtualWidth)"
        heightField.stringValue = "\(live.virtualHeight)"
        syncResolutionPopUp()
    }

    /// 按当前宽高回显预设档位；命中不到就落在「自定义」
    private func syncResolutionPopUp() {
        let w = Int(widthField.stringValue.trimmingCharacters(in: .whitespaces)) ?? -1
        let h = Int(heightField.stringValue.trimmingCharacters(in: .whitespaces)) ?? -1
        let index = ResolutionPreset.all.firstIndex(where: { $0.width == w && $0.height == h }) ?? ResolutionPreset.all.count
        resolutionPopUp.selectItem(at: index)
    }

    /// 当前下拉选中的预设；落在「自定义」时返回 nil
    private func selectedPreset() -> ResolutionPreset? {
        let index = resolutionPopUp.indexOfSelectedItem
        guard index >= 0, index < ResolutionPreset.all.count else { return nil }
        return ResolutionPreset.all[index]
    }

    /// 选中某个预设后把宽高回填到输入框；选「自定义」则保留当前手填值
    private func applyResolutionPreset() {
        guard let preset = selectedPreset() else { return }
        widthField.stringValue = "\(preset.width)"
        heightField.stringValue = "\(preset.height)"
    }

    /// 勾选框、下拉框这种「一下就定」的，立刻存
    @objc private func controlChanged(_ sender: Any?) {
        if let pop = sender as? NSPopUpButton, pop === resolutionPopUp {
            applyResolutionPreset()
        }
        persistSettings()
        // 勾选这种「一按就定」的，当场把结果写出来，别让人猜
        if let box = sender as? NSButton, box === loginBox {
            LoginItem.refreshBTM { [weak self] in self?.refreshLoginHint() }
            refreshLoginHint()
        }
    }

    /// 勾选框 + 标题 + 说明一起刷新，任何来源的状态变化都走这里
    private func refreshLoginRow() {
        let on = LoginItem.state == .on
        // 勾选框代表“想不想开机自启”，不是“系统此刻是否已放行”：
        // 待批准/被系统关掉时仍勾着，用户才能把它取消掉
        loginBox.state = (LoginItem.state == .off) ? .off : .on
        // 标题只说“没生效”，具体原因交给下一行说明，避免长状态把标题截断
        loginBox.title = on ? "开机自动启动" : "开机自动启动（当前未生效）"
        refreshLoginHint()
    }

    /// 登录项这一行的实时告警：仅在待批准 / 未放行 / 未开启时显示，正常开启不占行
    private func refreshLoginHint() {
        switch LoginItem.state {
        case .on:
            loginHintLabel.stringValue = ""
        case .pending:
            loginHintLabel.stringValue = "待批准：系统里没查到这条登录项，取消再勾一次或重启 PadLink；仍不行去「系统设置 → 通用 → 登录项与扩展 → 打开时」查看。"
        case .disabled:
            loginHintLabel.stringValue = "未放行：去「系统设置 → 通用 → 登录项与扩展 → 打开时」确认 PadLink。"
        case .off:
            loginHintLabel.stringValue = "未开启：下次开机不会自启。"
        }
        loginHintLabel.isHidden = loginHintLabel.stringValue.isEmpty
    }

    /// 输入框每敲一个字都存太勤，停手 0.4 秒再写一次
    private func scheduleSave() {
        guard !isLoadingValues else { return }
        saveDebounce?.invalidate()
        saveDebounce = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
            self?.persistSettings()
        }
    }

}

extension SettingsWindowController: NSWindowDelegate {
    /// 失焦就收起：焦点离开设置窗（自己子窗口切换或跑到别的 App）就不再留着，要看再从菜单打开。
    func windowDidResignKey(_ notification: Notification) {
        guard let window, window.isVisible else { return }
        window.orderOut(nil)
        log("设置窗点外面已收起")
    }
}

extension SettingsWindowController: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        if let field = obj.object as? NSTextField, field === widthField || field === heightField {
            syncResolutionPopUp()
        }
        scheduleSave()
    }

    /// 回车或点到别处就立刻存一次，并回填真正生效的值
    func controlTextDidEndEditing(_ obj: Notification) {
        saveDebounce?.invalidate()
        persistSettings()
        refreshNameSync()
    }
}

// MARK: - 应用主体

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var permissionTimer: Timer?
    private var lastPermissionKey = "__init__"
    private var permissionAlertShowing = false
    /// 本次启动是否清掉了安装包隔离属性。只有清过时，权限弹窗才补一句“重新授权一次”。
    private var clearedInstallerQuarantine = false
    private let controller = SidecarController()
    private let sleepGuard = SleepGuard()
    private let mask = PrivacyMask()
    private let hotCorner = HotCornerMonitor()
    private let virtualDisplay = VirtualDisplayManager()

    /// 除自建虚拟屏之外，系统里是否还有真实/其它显示器（HDMI、AirPlay、随航都算）
    /// 拔掉 HDMI 后 macOS 可能留下一块"没有名字"的占位屏，它不算真实屏
    /// 观察 AirPlay 目标屏出现多久了：连接过程中系统常先冒出一块只活一两秒的
    /// 「AirPlay Display」过渡屏。若当场认成真实屏，会先把虚拟屏拆掉再重建，
    /// 屏幕编号和主屏来回跳。所以这类屏要连续存在满 2 秒才算数。
    private var airPlaySeenAt: [CGDirectDisplayID: Date] = [:]

    private func airPlayScreenStable(_ id: CGDirectDisplayID) -> Bool {
        let live = Set(NSScreen.screens
            .filter { $0.localizedName.contains("AirPlay") }
            .map { DisplayUtil.displayID(of: $0) })
        airPlaySeenAt = airPlaySeenAt.filter { live.contains($0.key) }   // 丢掉的屏不留记录
        if let since = airPlaySeenAt[id] {
            return Date().timeIntervalSince(since) >= 2
        }
        airPlaySeenAt[id] = Date()
        return false
    }

    private func hasRealDisplay() -> Bool {
        let virtualID = virtualDisplay.displayID
        // 处于「iPad 镜像外接屏」时，系统只报一块屏（名字是 Sidecar Display），
        // 这时不能算「没有真实屏」，否则虚拟屏/重连判断全会歪
        if let ipad = DisplayUtil.sidecarScreen(),
           CGDisplayMirrorsDisplay(DisplayUtil.displayID(of: ipad)) != 0 {
            return true
        }
        return NSScreen.screens.contains { screen in
            let id = DisplayUtil.displayID(of: screen)
            if virtualID != 0 && id == virtualID { return false }
            // iPad 随航屏不算"真实屏"：它是我们要投过去的画布，不是外接显示器
            if let ipad = DisplayUtil.sidecarScreen(),
               DisplayUtil.displayID(of: ipad) == id { return false }
            // AirPlay 过渡屏先观察 2 秒，稳定了才认（真接 AirPlay 电视时 2 秒后就照常算真实屏）
            if screen.localizedName.contains("AirPlay") && !airPlayScreenStable(id) { return false }
            return !screen.localizedName.isEmpty
        }
    }

    /// 有线自动连接是否放行：普通模式看「插线自动连接」勾选；无头 MacBook 模式强制放行。
    private var autoConnectWiredAllowed: Bool {
        Store.shared.settings.autoConnect || Store.shared.settings.headlessMacBookMode
    }

    /// 无线自动连接是否放行：普通模式看「Wi-Fi 自动连接」+「插线自动连接」两个勾选；
    /// 无头 MacBook 模式强制放行（没插线时走无线兜底）。
    private var autoConnectWiFiAllowed: Bool {
        (Store.shared.settings.autoConnectWiFi || Store.shared.settings.headlessMacBookMode)
            && autoConnectWiredAllowed
    }


    /// 那块 iPad 屏还活着吗？拔线后系统常把死屏继续挂在列表里十几秒，
    /// 只看「屏在不在」会把它当成正常画面，干等它自己摘。
    private func ipadScreenState() -> (alive: Bool, text: String)? {
        guard let ipad = DisplayUtil.sidecarScreen() else { return nil }
        let id = DisplayUtil.displayID(of: ipad)
        let active = CGDisplayIsActive(id) != 0
        let asleep = CGDisplayIsAsleep(id) != 0
        let online = CGDisplayIsOnline(id) != 0
        return (active && !asleep && online, "active=\(active) asleep=\(asleep) online=\(online)")
    }

    /// 真实显示器接入后，把虚拟屏和它对 iPad 的镜像一起撤掉，绝不动真实屏的排布
    private func releaseVirtualIfRealDisplayAppeared(_ reason: String) {
        guard virtualDisplay.isActive, hasRealDisplay() else { return }
        if let screen = DisplayUtil.sidecarScreen() {
            virtualDisplay.unmirror(display: DisplayUtil.displayID(of: screen))
        }
        virtualDisplay.destroy()
        Store.shared.mutate { $0.headlessMode = false }
        log("检测到\(reason)，已释放虚拟屏与镜像，真实显示器不受影响")
        refreshUI()
    }

    /// 屏幕拓扑变化的总入口：有真实屏就让位，没有真实屏就自己撑住并连 iPad
    private var lastTopologySignature = ""
    /// skipSettle：开机首轮专用，跳过 6 秒防抖（那时不存在拔线闪断，等它只是拖慢连接）
    private func syncDisplayTopology(_ reason: String, skipSettle: Bool = false) {
        guard !isTerminating else { return }   // 退出途中只释放，不再重排屏幕（1.7.19）
        // 只有真实屏、iPad 屏、虚拟屏全都没有时，才解除手动断开去救画面；
        // 虚拟屏还在撑时尊重用户的手动断开，避免刚断开又被自动重连顶回来。
        if !hasRealDisplay() && !hasIPadScreen() && !virtualDisplay.isActive && userRequestedDisconnect {
            log("当前没有任何可用屏幕，解除「手动断开」的限制以恢复画面（原因：\(reason)）")
            userRequestedDisconnect = false
        }
        let names = NSScreen.screens.map { "\($0.localizedName)#\(DisplayUtil.displayID(of: $0))" }.joined(separator: ",")
        let sign = "真实屏=\(hasRealDisplay()) iPad屏=\(hasIPadScreen()) 虚拟屏=\(virtualDisplay.isActive) 屏幕数=\(NSScreen.screens.count) 屏幕=[\(names)]"
        if sign != lastTopologySignature {
            lastTopologySignature = sign
            log("拓扑：\(sign)")
        }
        if virtualDisplay.isActive {
            if hasRealDisplay() {
                releaseVirtualIfRealDisplayAppeared(reason)
                scheduleInstallerCleanupOffer()
                return
            }
            if hasIPadScreen() {
                promoteIPadToMain(reason)
                scheduleInstallerCleanupOffer()
                return
            }
        }
        // 无头 MacBook 模式：内屏损坏仍被枚举成真实屏、也没有虚拟屏兜底；
        // iPad 一连上就强制挪为主屏，其余显示器镜像 iPad。
        if Store.shared.settings.headlessMacBookMode, hasIPadScreen(), !virtualDisplay.isActive {
            promoteIPadToMain(reason)
            return
        }
        // 开关已关但遗留了强制布局（关开关时 iPad 不在、或重启后镜像组还在）：重连后退回扩展。
        // 手动快捷键切出来的布局不归这里管，别把它当遗留布局拆掉。
        // 存底镜像目标非空说明还有一套主推布局在生效，哪怕手动标记漏置位，也不能当遗留拆回。
        let otherMir = otherMirrorsIPad()
        // 手动快捷键切出来的布局不归还原逻辑拆（下面条件也挡着），判定恒为「不动手」，
        // 不每 3 秒刷同一条结论；只在非手动、可能真正拆回的场景记判定。
        if !manualLayoutActive && (forcedLayoutActive || otherMir) {
            log("遗留还原判定：manual=\(manualLayoutActive) forced=\(forcedLayoutActive) otherMir=\(otherMir) 存底=\(forcedMirrorTargets)")
        }
        if !Store.shared.settings.headlessMacBookMode, hasIPadScreen(),
           !manualLayoutActive, forcedMirrorTargets.isEmpty,
           forcedLayoutActive || otherMir {
            revertForcedLayout(reason: "重连后还原无头 MacBook 模式遗留布局")
        }
        // 拔线/会话结束时系统会短暂重排显示列表（真屏可能闪没 1–2 秒），先按住别急着兜底。
        // 唯独开机首轮不等（skipSettle）：那时没有拔线闪断可防，干等 6 秒纯属拖慢连接。
        // 真实屏和 iPad 屏同一时刻都不在了 = 真拔线，系统把 Sidecar 会话一起拆了。
        // 显示器打盹 / 切 HDMI 信号源时 iPad 屏还在，所以这条能把它俩分开（1.5.31）
        // 「刚拔掉 iPad 线」要排除在外：那时 iPad 屏本来就不在，别把外接屏的 1–2 秒闪没当成真拔线。
        // 但如果 USB 是 10 秒内刚拔的、紧接着就零屏，那基本是人在连拔两根线，可以直接兜底（1.5.34）
        let justUnpluggedUSB = Date().timeIntervalSince(usbUnpluggedAt) < 10
        let hardUnplug = !hasRealDisplay() && !hasIPadScreen() && (!cableUnplugPause || justUnpluggedUSB)
        if !hasRealDisplay() {
            // 开机 1.2 秒内一律按住：显示器刚接通时系统只报一块没名字的占位屏（如 #4），
            // 一眼判「零屏」会走无头兜底、并用 Wi-Fi 把 iPad 连上（1.5.27）
            if Date().timeIntervalSince(appStartedAt) < 0.6 { return }
            if skipSettle || hardUnplug || Date().timeIntervalSince(appStartedAt) < 4.0 {
                // 开机 4 秒内不等 6 秒防抖：那时没有拔线闪断可防，等它只会拖慢
                // 「真没外接屏」的人。真拔线同样不等——那 6 秒纯粹是黑屏。
                // 其余情况回到防抖：显示器休眠、切 HDMI 信号源时真屏会闪没 1–2 秒（1.5.29）
                noRealDisplaySince = nil
            } else if let since = noRealDisplaySince {
                if Date().timeIntervalSince(since) < 6 { return }
            } else {
                noRealDisplaySince = Date()
                return
            }
        } else {
            noRealDisplaySince = nil
        }
        if !hasRealDisplay() && !hasIPadScreen() && !virtualDisplay.isActive {
            // 拔线暂停的本意是「有外接屏在，不必再用 iPad 顶」。可要是连外接屏也没了、
            // 一块屏都不剩，再暂停就等于把这个 Mac 逼到黑屏（1.5.32 实测：先拔 USB、
            // 再拔 HDMI → 不建虚拟屏、也不连 iPad）。这里解除暂停，继续走无头兜底。
            if cableUnplugPause {
                cableUnplugPause = false
                log("零屏且处于拔线暂停：解除暂停，改走无头兜底（否则这台 Mac 没有可用屏幕）")
            }
            // 正在握手 / 刚发起过 15 秒内：随航建会话时系统会重排显示列表（真屏一闪没、iPad 屏变无名占位）。
            // 这时若按“没有真实屏”建虚拟屏，会把系统正在建的会话顶掉——日志里
            // 「屏挂上后又被拆掉，立刻重连」多半就是这么来的。宁可先等，让系统把会话建完。
            if isConnecting || (!hardUnplug && Date().timeIntervalSince(lastAttemptAt) < 15) {
                if !loggedHandshakeSkip {
                    loggedHandshakeSkip = true
                    log("连接进行中，屏幕重排属正常，暂不建虚拟屏兜底")
                }
                return
            }
            loggedHandshakeSkip = false
            handleNoRealDisplay(reason)
            return
        }
        // 虚拟屏已经在撑着了，但 iPad 还没接上：补一次连接，别停在"只有一块看不见的屏"
        if !hasRealDisplay() && !hasIPadScreen() && virtualDisplay.isActive {
            let settings = Store.shared.settings
            guard !cableUnplugPause else { return }
            guard autoConnectWiredAllowed, !isConnecting, !userRequestedDisconnect else { return }
            // USB 在位（包括启动时就已经插着）：交给 USB 分支，别让“虚拟屏就绪”的 Wi‑Fi 补连插一脚。
            // 日志里插线后先连上、又掉一下再补连一次，就是这两条路径抢会话。
            if lastIPadOnUSB {
                if !loggedUSBInsertPriority {
                    loggedUSBInsertPriority = true
                    log("USB 在位，虚拟屏补连让路给 USB")
                }
                return
            }
            // 只有 iPad 确实在 USB 或 Wi‑Fi 上时才有必要发起，且两次尝试至少隔 60 秒
            let reachable = lastIPadOnUSB || networkBrowser.hasIPad(matching: settings.ipadName)
            guard reachable else { return }
            // 首次 8 秒就重试，之后逐步放慢到 60 秒，避免秒级风暴又不必干等
            let wait = min(60.0, 8.0 * pow(2.0, Double(min(headlessAttempts, 3))))
            guard Date().timeIntervalSince(lastHeadlessAutoConnect) >= wait else { return }
            lastHeadlessAutoConnect = Date()
            headlessAttempts += 1
            log("第 \(headlessAttempts) 次尝试补连（间隔 \(Int(wait)) 秒）")
            performConnect(trigger: "虚拟屏就绪但 iPad 未连接", silent: true)
        }
    }

    /// 零真实屏：自动建虚拟屏，再把 iPad 连起来当主屏
    private func handleNoRealDisplay(_ reason: String) {
        log("检测到没有真实显示器（\(reason)），自动开启无显示器模式")
        guard createVirtualDisplay() else {
            log("虚拟屏创建失败，保持原状")
            return
        }
        Store.shared.mutate { $0.headlessMode = true }
        log("虚拟屏已建立，系统渲染有了落脚点")
        refreshUI()
        guard !cableUnplugPause else { return }
        guard autoConnectWiredAllowed, !hasIPadScreen(), !isConnecting else { return }
        // 原来等 1.5 秒让系统把虚拟屏登记好；实测 0.5 秒够用，
        // 早发起就能早看到屏（万一系统还没就绪，失败后 1 秒会自动再试）
        // 0.5 秒是 1.8.1 的保守值；实测 0.2 秒系统已登记虚拟屏，再压 0.3 秒。
        let startupDelay = 0.2
        let generation = connectGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + startupDelay) { [weak self] in
            guard let self, !self.userRequestedDisconnect, self.connectGeneration == generation else { return }
            guard !self.isConnecting else { return }
            guard !self.hasIPadScreen() else { return }
            // 这 0.5 秒里真实屏可能已经回来了（开机/唤醒时显示器刚登记完）：
            // 那就撤销这次补连，别在有外接屏的情况下用 Wi-Fi 连 iPad（1.5.27）
            guard !self.hasRealDisplay() || Store.shared.settings.headlessMacBookMode else {
                log("真实屏已恢复，撤销这次无头补连")
                return
            }
            // USB 记录在位或已经枚举出来：交给 USB 路径，别让 Wi‑Fi 抢会话
            guard !self.cableUnplugPause, !self.lastIPadOnUSB else {
                log("USB 在位或拔线暂停中，暂不做无头 Wi‑Fi 补连")
                return
            }
            guard !SystemProbe.hasIPadOnUSB(matching: Store.shared.settings.ipadName,
                                            sidecarNames: self.controller.apiDeviceNames()) else {
                log("启动 USB 已枚举到，撤销无头 Wi‑Fi 补连，交给 USB")
                return
            }
            self.performConnect(trigger: "无真实屏，自动连接 iPad", silent: true)
        }
    }

    /// 把 iPad 屏挪到原点当主屏：菜单栏与窗口都落到 iPad 上，虚拟屏退到旁边当隐形工作区
    /// 不镜像、不销毁，这两件事都会让随航当场掉线
    private func promoteIPadToMain(_ reason: String, forced forcedOverride: Bool? = nil, userInitiated: Bool = false) {
        guard !isTerminating else { return }   // 退出途中不再重排
        let forced = forcedOverride ?? Store.shared.settings.headlessMacBookMode
        // 有真实屏时不该把 iPad 挪去当主屏：拔插瞬间屏幕名单会乱跳，
        // 那一两秒里误判「没有真实屏」就会白配一次（今天日志里 5 次「设 iPad 为主屏失败」）。
        // 无头 MacBook 模式是用户显式开启的例外：内屏损坏仍被枚举成真实屏，需要强制 iPad 当主屏。
        guard !hasRealDisplay() || forced else { return }
        guard let ipad = DisplayUtil.sidecarScreen() else { return }
        let ipadID = DisplayUtil.displayID(of: ipad)
        let virtualID = virtualDisplay.displayID
        guard ipadID != 0, ipadID != virtualID else { return }

        // 要挂到 iPad 上的镜像目标：普通无头模式只挂虚拟屏；无头 MacBook 模式再带上其余真实屏。
        // 真实屏瞬时 inactive / 未进 NSScreen 枚举时仍要带上，用在线屏列表兜底，别漏挂镜像。
        var mirrorTargets: [CGDirectDisplayID] = []
        if virtualID != 0 { mirrorTargets.append(virtualID) }
        if forced {
            for id in DisplayUtil.onlineDisplayIDs() {
                if id != 0, id != ipadID, id != virtualID { mirrorTargets.append(id) }
            }
        }
        // 普通无头路径沿用旧闸门：必须有虚拟屏兜底；强制模式没有虚拟屏也照常挪主屏
        if !forced, virtualID == 0 { return }

        let origin = CGDisplayBounds(ipadID).origin
        let alreadyMain = origin.x == 0 && origin.y == 0
        let allMirrored = mirrorTargets.allSatisfy { CGDisplayMirrorsDisplay($0) == ipadID }
        if alreadyMain && allMirrored { return }

        let targetKey = "\(ipadID)-" + mirrorTargets.map { String($0) }.joined(separator: ",")
        let now = Date()
        let sinceLast = now.timeIntervalSince(lastPromoteAt)
        // 同一个组合刚失败过：30 秒内不再重配。否则这一步一旦失败，
        // 每次屏幕变化/3 秒轮询都会再配一遍，屏幕一直闪、日志刷屏。
        if lastPromoteFailKey == targetKey, now.timeIntervalSince(lastPromoteFailAt) < 30 {
            promoteSkipped += 1
            return
        }
        // 用户主动按快捷键/菜单触发的反向切换不卡重复节流：快速连按第二下想切回去时必须生效；
        // 轮询、屏幕变化等系统触发仍走 1.5 秒同目标去重，避免同一布局被反复重配。
        if !userInitiated, shouldSkipPromote(key: targetKey, now: now) {
            promoteSkipped += 1
            log("跳过重复重配：\(String(format: "%.1f", sinceLast)) 秒前刚配置过同一目标（累计应用 \(promoteApplied) 次、跳过 \(promoteSkipped) 次）")
            return
        }
        log("主屏调整：iPad id=\(ipadID) 目标=\(mirrorTargets.map { String($0) }.joined(separator: ",")) alreadyMain=\(alreadyMain) allMirrored=\(allMirrored)")

        /// 记一次失败：30 秒内不再动这块屏，同一组合的失败日志只记一次
        func noteFailure(_ text: String) {
            lastPromoteFailKey = targetKey
            lastPromoteFailAt = Date()
            if promoteFailedLoggedKey != targetKey {
                promoteFailedLoggedKey = targetKey
                log(text)
            }
        }

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let cfg = config else {
            noteFailure("开启显示器配置失败，30 秒内不再重试")
            return
        }
        CGConfigureDisplayOrigin(cfg, ipadID, 0, 0)
        // 先把手动/强制意图落上：配置提交触发的屏幕变化通知，可能在本方法后置代码之前
        // 就回到拓扑观察者；标记晚一步，刚推好的布局会被当成遗留布局自动拆回去。
        if forced {
            forcedMirrorTargets = mirrorTargets
            if forcedOverride == true {
                manualLayoutActive = true
            } else {
                forcedLayoutActive = true
            }
        }
        func rollbackProvisional() {
            forcedMirrorTargets = []
            manualLayoutActive = false
            forcedLayoutActive = false
        }
        var mirrorErr: CGError = .success
        for target in mirrorTargets {
            let err = CGConfigureDisplayMirrorOfDisplay(cfg, target, ipadID)
            if err != .success { mirrorErr = err }
        }
        if CGCompleteDisplayConfiguration(cfg, .permanently) == .success {
            if mirrorErr == .success {
                lastPromoteKey = targetKey
                lastPromoteAt = Date()
                lastPromoteFailKey = ""
                promoteFailedLoggedKey = ""
                promoteApplied += 1
                log("\(reason)时：iPad 当主屏，其余显示器镜像 iPad（第 \(promoteApplied) 次配置，累计跳过 \(promoteSkipped) 次）")
            } else {
                // 位置挪好了、镜像没成：记下这次失败，别再每 3 秒配一遍
                rollbackProvisional()
                noteFailure("\(reason)时：显示器镜像失败 code=\(mirrorErr.rawValue)，30 秒内不再重试（屏编号一变会重新尝试）")
            }
        } else {
            CGCancelDisplayConfiguration(cfg)
            rollbackProvisional()
            noteFailure("设 iPad 为主屏失败，30 秒内不再重试")
        }
    }

    /// 防抖判断：目标完全相同、且距上次成功配置不到 1.5 秒才跳过
    private func shouldSkipPromote(key: String, now: Date) -> Bool {
        key == lastPromoteKey && now.timeIntervalSince(lastPromoteAt) < 1.5
    }

    private func hasIPadScreen() -> Bool {
        DisplayUtil.sidecarScreen() != nil
    }

    /// 会话掉线/被系统断开后，清掉本次会话的手动/强制布局标记：
    /// 下次重连默认走扩展排列，不沿用上次的镜像、主屏布局（⌃⇧M 切出来的镜像不会被带到新会话）。
    private func resetSessionLayoutFlags() {
        manualLayoutActive = false
        forcedLayoutActive = false
        forcedMirrorTargets = []
    }

    /// 提示框专用：当前是否真有一块人能看到、能点按钮的屏？
    /// 不能直接用 hasRealDisplay()：iPad 镜像虚拟屏时它会返回 true，
    /// 可一旦随航会话已经掉了，剩下的虚拟屏/死屏没人看得见，模态框就会变成死锁（1.8.54）
    private func hasVisibleScreenForPrompt() -> Bool {
        let virtualID = virtualDisplay.displayID
        return NSScreen.screens.contains { screen in
            let id = DisplayUtil.displayID(of: screen)
            if virtualID != 0 && id == virtualID { return false }
            if screen.localizedName.isEmpty { return false }
            return CGDisplayIsActive(id) != 0 && CGDisplayIsAsleep(id) == 0
        }
    }

    private var settingsWindow: SettingsWindowController?
    private var helpWindow: HelpWindowController?
    private var donateWindow: DonateWindowController?
    /// 无头模式下点「退出」时弹的确认窗（点窗口外即取消）
    private var quitConfirm: QuitConfirmController?
    /// 是否为菜单里点「退出 PadLink」，用于在日志里区分退出原因
    private var quitFromMenu = false
    /// 显示器重配防抖：目标配置完全相同、且离上次成功配置不到 1.5 秒就跳过，
    /// 只削「同一件事连发」，真实拓扑变化（显示器 id 变了）照常执行
    private var lastPromoteKey = ""
    private var lastPromoteAt = Date.distantPast
    /// 上一次失败的目标组合与时间：同一个组合 30 秒内不再重配
    private var lastPromoteFailKey = ""
    private var lastPromoteFailAt = Date.distantPast
    /// 已经记过失败日志的目标组合（同一个组合只记一次，不刷屏）
    private var promoteFailedLoggedKey = ""
    private var promoteApplied = 0
    private var promoteSkipped = 0
    /// 本次会话是否处于「无头 MacBook 模式」强制布局（iPad 主屏、其余屏镜像 iPad）。
    /// 关掉开关后用来判断要不要把遗留布局退回扩展；重连/重启后也能靠镜像关系兜底识别。
    private var forcedLayoutActive = false
    /// 本次会话是否处于「主副屏切换」手动强制布局（快捷键触发，不对应任何固定开关）。
    /// 拓扑轮询的遗留还原不能动它，避免手动推好的主屏/镜像被自动拆回。
    private var manualLayoutActive = false
    /// 强制布局下挂到 iPad 上的镜像目标屏 ID 存底：镜像合并后系统枚举只剩主屏，
    /// 还原时现场列表可能找不到被镜像的那块屏，靠这份存底拆镜像。
    private var forcedMirrorTargets: [CGDirectDisplayID] = []

    private var usbPollTimer: Timer?
    private var alertWatchdogTimer: Timer?
    private var screenPollTimer: Timer?
    private var lastIPadOnUSB = false
    /// 上一次看到的“自动连接”开关：用户从关到开时补查一次 USB，线已经插着也能立刻连。
    private var lastObservedAutoConnect: Bool?
    /// iPad 已插上、却迟迟没连上的起始时间，用来决定菜单栏图标要不要亮橙点
    private var waitingSince: Date?
    private var lastConnected = false
    private var isConnecting = false
    /// 退出流程已经开始：定时器和通知晚到，不许再重排屏幕拓扑（1.7.19）
    private var isTerminating = false
    /// 每次「手动断开 / 手动连接 / USB 插拔」都递增；连接任务拿旧代次就作废，
    /// 避免延迟任务或后台连接覆盖用户刚刚表达的意图（1.7.18 修）
    private var connectGeneration = 0
    /// 手动连接撞上后台连接时先排队，等上一轮收尾后立刻发起，不被 isConnecting 静默吞掉
    private var pendingManualConnect = false
    private let networkBrowser = BonjourBrowser()
    private var reconnectAttempts = 0
    /// 连续自动重连的上限。iPad 彻底不在线（关了 Wi-Fi/蓝牙）时，系统每撞一次就弹一个
    /// 「无法连接」，无限每 60 秒重试＝弹窗堆满一屏。试满就停，等 iPad 回线上或用户手动点（1.8.41）
    private static let maxAutoReconnectAttempts = 6
    /// 「设备被占用」专用退避轮次：占用是残留会话没释放，短间隔重试只会一遍遍撞菜单，
    /// 25 秒冷启动一次、最多 3 轮；期间插线或手动点「立即连接」即恢复。
    private static let maxBusyAttempts = 3
    private var busyAttempts = 0
    /// 本轮连接结果是否为「被占用」，收尾时据此走长冷却，不混进普通短退避
    private var busyOutcome = false
    /// 拆镜像在线失败后的延迟重试上限（含首次重试）：隔 2.5 秒一轮，最多两轮
    private static let maxUnmirrorRetryAttempts = 2
    /// 已经因为撞满上限而暂停：只记一次日志，别每轮刷
    private var autoReconnectCapped = false
    private var userRequestedDisconnect = false

    /// 本次运行实际连的那台 iPad。USB 插任意一台时可能不同于设置里的名称；
    /// 不写回设置，Wi‑Fi 首选仍然按设置走。
    private var activeIPadName: String?
    /// 多 iPad 模式下的稳定身份；只在显式连接/切换时使用。
    private var activeIPadID: String?

    /// 断开当前会话：有稳定 ID 优先按 ID 断，ID 拿不到再退回名字；同名/改名时不会断错。
    private func disconnectActive(fallbackName: String) -> Bool {
        if let id = activeIPadID, controller.apiDisconnect(deviceID: id) { return true }
        return controller.apiDisconnect(ipadName: fallbackName)
    }
    private let multiIPadController = MultiIPadController()
    private var multiIPadWindow: MultiIPadWindowController?
    /// 正在多 iPad 切换：断开旧屏后的 3 秒轮询不许触发自动重连，否则会把旧会话抢回来。
    private var multiSwitchInProgress = false
    /// 有外接屏时把 iPad 数据线拔掉＝想结束随航：本次运行内不再自动连（含 Wi-Fi）
    private var cableUnplugPause = false
    /// 启动阶段（启动后首次 USB 连接）的拔线标记：只用于认“这是启动阶段第一次拔线”，
    /// 仍然按正常逻辑短暂回连接收提示，再断开；不保持 Wi‑Fi。
    private var startupUSBPending = false
    private var startupUSBDetectedAt: Date?
    private var startupUSBWindowUsed = false
    /// 启动阶段只凭「随航有线位」判断有线的时刻；只用于按住 Wi‑Fi，不写 lastIPadOnUSB。
    private var startupWiredHintAt: Date?
    /// 这一次拔线已经主动踢过一次 Wi-Fi 补连，别重复发
    private var unplugWiFiKicked = false
    /// 拔线“回连接收提示”的轮次；插回线或再次拔线就作废旧轮次，避免误断
    private var unplugCleanupGeneration = 0
    /// 暂停期间“跳过兜底”只记一次日志，别每次都刷
    /// 连接握手期间“跳过兜底”只记一次日志
    private var loggedHandshakeSkip = false
    /// 手动连接失败后先记下原因，重试仍不成功才弹窗
    private var pendingManualAlert: String?
    /// Wi-Fi 探测上一次“有没有发现 iPad”，只在结论变化时写日志，避免逐条刷屏
    private var lastBrowserHadIPad = false
    /// 「USB 刚插回、补连让路」只记一次日志，别每次轮询都刷
    private var loggedUSBInsertPriority = false
    /// 启动时「没有真实屏、虚拟屏还没建」只记一次日志，避免 1/4/10/20 秒四次刷屏
    private var loggedLaunchFootholdSkip = false
    /// iPad 刚插上 USB 的时刻：系统从 Wi-Fi 切到 USB 会把会话拆掉，这时要立刻补连、不用退避
    private var usbInsertedAt = Date.distantPast
    /// 最后一次「iPad 从 USB 拔开」的时间：刚拔线又零屏，基本等于人在拔线，不必再观察是否打盹
    private var usbUnpluggedAt = Date.distantPast
    /// 进程启动时刻，用于开机首轮给显示器留登记时间（1.5.27）
    private let appStartedAt = Date()
    /// 本次进程是不是在 Mac 刚启动的阶段拉起来的；只用来打启动阶段标记，拔线逻辑仍走收提示。
    private let launchedDuringBoot = ProcessInfo.processInfo.systemUptime < 600
    /// 「没有真实屏」第一次出现的时间，用来过滤显示列表的短暂抖动
    private var noRealDisplaySince: Date?
    /// 上一次「随航连接成功」的时间，用来判断掉线是“刚连上就被顶掉”
    private var lastConnectAt = Date(timeIntervalSince1970: 0)
    /// 最近一次“发起连接”的时刻（用来判断开机时两个补连是否在抢同一次会话）
    private var lastAttemptAt = Date(timeIntervalSince1970: 0)
    private var lastHeadlessAutoConnect = Date.distantPast
    private var headlessAttempts = 0
    private var lastIPadSeenOnWiFi = false
    private var wifiRetryAttempts = 0
    private var wifiRetryPending = false

    // MARK: 生命周期

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 启动链路拆成五段，每段各管一件事；顺序不能乱（自检必须在建状态栏之前认领参数）
        prepareLaunchState()      // 1. 崩溃自愈标记 +「启动」日志
        handleStartupSelfChecks() // 2. 带参数启动＝自检，跑完直接退出
        // DMG 拖拽安装不经过 install.sh，先清掉下载包留下的隔离属性；
        // 否则 macOS 27 重启后会撤销辅助功能授权（1.8.52）
        clearedInstallerQuarantine = clearPadLinkInstallerQuarantine()
        // 登录项迁移/补注册放到自检之后：自检是只读的，不能顺手改系统状态
        LoginItem.migrateIfNeeded()
        LoginItem.restoreIfWanted()
        LoginItem.registerOnFirstLaunch()
        LegacyInstallCleanup.run()
        setupStatusItem()         // 3. 状态栏图标与菜单
        syncGlobalHotKeys()       // 3.5 把用户设的组合键注册成系统级热键
        restoreInitialState()     // 4. 初始 iPad 状态、屏幕拓扑、镜像清理
        startBackgroundServices() // 5. 定时器、系统通知、Wi-Fi 发现
    }

    /// 第 1 段：判断这次是不是正常启动，处理「上次异常退出」的标记
    private func prepareLaunchState() {
        // 带参数启动＝命令行自检（--probe/--menudump/--diag 等），跑完就 exit(0)。
        // 这类运行不算一次「启动」，也绝不能碰 padlinkRunning 标记：
        // 否则自检退出后标记留 true，下次正常启动会误报「上次是异常退出」并走崩溃兜底。
        let isSelfCheckRun = CommandLine.arguments.count > 1
        if !isSelfCheckRun {
            // 安装脚本在优雅退出失败时会 pkill：这种「退出」是升级流程的一部分，
            // 用一个临时标记认出来，别把它记成崩溃，否则日志里天天出现吓人的一行。
            let forcedByInstall = padLinkFlagExists("padlink-force-quit.flag")
            if forcedByInstall { padLinkClearFlag("padlink-force-quit.flag") }
            // 上次若是崩溃/被系统杀掉，标记会留在 true：本次属于「被自动拉起来」
            if UserDefaults.standard.bool(forKey: "padlinkRunning"), !forcedByInstall {
                log("上次是异常退出（崩溃或被系统结束），本次自动恢复")
            }
            UserDefaults.standard.set(true, forKey: "padlinkRunning")
            log("启动 PadLink \(kAppVersion)")
        }

    }

    /// 第 2 段：--menudump / --helpshot 等自检开关，命中就打印并 exit
    private func handleStartupSelfChecks() {
        // 自检：打印「权限缺哪几项」，供测试与诊断用（不弹窗、不打扰）
        if CommandLine.arguments.contains("--permaudit") {
            LoginItem.refreshBTMSync()
            let issues = permissionIssues()
            print(issues.isEmpty ? "权限核验：辅助功能已到位" : "权限缺失：" + issues.map { $0.name }.joined(separator: "、"))
            print("登录项状态：\(LoginItem.statusText)")
            exit(0)
        }
        // 自检：打印当前挂载的 PadLink 安装包，不弹窗、不删除
        if CommandLine.arguments.contains("--installercheck") {
            let installers = mountedPadLinkInstallers()
            var out = "挂载安装包：\(installers.count)\n"
            for installer in installers {
                out += "卷：\(installer.volumePath) / dmg：\(installer.imagePath ?? "未识别")\n"
            }
            FileHandle.standardOutput.write(out.data(using: .utf8)!)
            exit(0)
        }
        // 自检：按「已连接 / 未连接」两种状态各构建一次菜单，把条目打印出来（不发起连接）
        if CommandLine.arguments.contains("--menudump") {
            LoginItem.refreshBTMSync()   // 自检要立刻拿到真实状态，不能等后台缓存
            var out = ""
            for connected in [true, false] {
                lastConnected = connected
                isConnecting = false
                menuNeedsUpdate(menu)
                let titles = menu.items.map { item -> String in
                    if item.isSeparatorItem { return "─" }
                    var text = item.title + (item.isEnabled ? "" : "（灰）")
                    if !item.keyEquivalent.isEmpty {
                        let display = Shortcut(key: item.keyEquivalent, modifiers: item.keyEquivalentModifierMask).display
                        text += " [\(display)]"
                    }
                    return text
                }
                out += "connected=\(connected): \(titles.joined(separator: " / "))\n"
            }
            FileHandle.standardOutput.write(out.data(using: .utf8)!)
            exit(0)
        }

        // 自检：核对显示器重配防抖的判断条件（不真的动显示器）
        if CommandLine.arguments.contains("--promotetest") {
            lastPromoteKey = "101-202"
            lastPromoteAt = Date()
            var out = ""
            out += "相同目标、立刻再配: \(shouldSkipPromote(key: "101-202", now: Date()))（期望 true）\n"
            out += "相同目标、2 秒后: \(shouldSkipPromote(key: "101-202", now: Date().addingTimeInterval(2)))（期望 false）\n"
            out += "不同目标、立刻: \(shouldSkipPromote(key: "303-404", now: Date()))（期望 false）\n"
            FileHandle.standardOutput.write(out.data(using: .utf8)!)
            exit(0)
        }

        // 自检：没连着时按「断开随航」必须什么都不做（不能把开关点成连接）
        if CommandLine.arguments.contains("--disconnectguard") {
            LoginItem.refreshBTMSync()
            let name = Store.shared.settings.ipadName
            var out = ""
            out += "按下前：\(SystemProbe.hasIPadDisplay(matching: name) ? "已连接" : "未连接")\n"
            performDisconnect()
            RunLoop.current.run(until: Date().addingTimeInterval(2))
            out += "按下后：\(SystemProbe.hasIPadDisplay(matching: name) ? "已连接（错：被点成连接）" : "未连接（对：没被点成连接）")\n"
            out += "自动连接暂停标志 userRequestedDisconnect=\(userRequestedDisconnect)（期望 false）\n"
            FileHandle.standardOutput.write(out.data(using: .utf8)!)
            exit(0)
        }

        // 自检：显示锁屏遮罩，模拟敲一下键盘，看按键会不会触发解锁（不弹系统验证）
        if CommandLine.arguments.contains("--masktest") {
            let mask = PrivacyMask()
            mask.probeMode = true
            mask.show()
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            var out = ""
            let window = NSApp.windows.first { $0 is MaskWindow }
            out += "遮罩窗口存在: \(window != nil)\n"
            out += "是key窗口: \(window?.isKeyWindow ?? false)\n"
            out += "第一响应者: \(window?.firstResponder.map { String(describing: type(of: $0)) } ?? "无")\n"
            if let window,
               let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil,
                                            characters: "a", charactersIgnoringModifiers: "a",
                                            isARepeat: false, keyCode: 0) {
                window.sendEvent(event)
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            out += "按键触发解锁: \(mask.probeTriggered)\n"
            mask.hide()
            FileHandle.standardOutput.write(out.data(using: .utf8)!)
            exit(0)
        }

        // 自检：遮罩盖到了哪几块屏（列出每块屏与每个遮罩窗口的实际位置）
        if CommandLine.arguments.contains("--maskwindows") {
            let mask = PrivacyMask()
            mask.probeMode = true
            mask.show()
            RunLoop.current.run(until: Date().addingTimeInterval(0.6))
            var out = "屏幕数：\(NSScreen.screens.count)\n"
            for (i, sc) in NSScreen.screens.enumerated() {
                out += "屏\(i + 1)：frame=\(sc.frame) 名称=\(sc.localizedName)\n"
            }
            for w in NSApp.windows where w is MaskWindow {
                out += "窗口：frame=\(w.frame) visible=\(w.isVisible) 所在屏=\(w.screen?.localizedName ?? "nil") level=\(w.level.rawValue)\n"
            }
            FileHandle.standardOutput.write(out.data(using: .utf8)!)
            mask.hide()
            exit(0)
        }

        // 自检：走真实验证流程，看系统验证框能不能浮在遮罩之上（20 秒内没结果就按超时处理）
        if CommandLine.arguments.contains("--maskauth") {
            let mask = PrivacyMask()
            mask.show()
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
            mask.probeAuthenticate()
            RunLoop.current.run(until: Date().addingTimeInterval(20))
            let out = "遮罩仍显示: \(mask.isActive)\n"
            mask.hide()
            FileHandle.standardOutput.write(out.data(using: .utf8)!)
            exit(0)
        }

        // 自检：把菜单栏图标的三种状态放大导出，核对小点颜色与位置
        if CommandLine.arguments.contains("--iconshot") {
            let path = screenshotPath(default: "/tmp/padlink_icons.png")
            let side: CGFloat = 18
            let scale: CGFloat = 6
            let width = Int(side * 3 * scale)
            let height = Int(side * scale)
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { exit(1) }
            rep.size = NSSize(width: side * 3, height: side)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: side * 3, height: side).fill()
            let states: [IconState] = [.connected, .disconnected, .stalled]
            for (index, state) in states.enumerated() {
                if let icon = menuBarIcon(state: state) {
                    icon.draw(in: NSRect(x: side * CGFloat(index), y: 0, width: side, height: side))
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: path))
                FileHandle.standardOutput.write("图标已写入 \(path) \(width)x\(height)\n".data(using: .utf8)!)
            }
            exit(0)
        }

        // 自检：把使用说明窗口整份截图，用于核对排版与字数
        // 自检：把「退出确认窗」渲染成 PNG，方便核对样式（不显示、不阻塞）
        if CommandLine.arguments.contains("--quitconfirm-shot") {
            let controller = QuitConfirmController(onLock: {}, onQuit: {}, onClose: {})
            guard let window = controller.window, let content = window.contentView else { exit(1) }
            content.layoutSubtreeIfNeeded()
            guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { exit(1) }
            content.cacheDisplay(in: content.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                let path = screenshotPath(default: "/tmp/padlink_quitconfirm.png")
                try? data.write(to: URL(fileURLWithPath: path))
                FileHandle.standardOutput.write("截图已写入 \(path) 尺寸 \(rep.pixelsWide)x\(rep.pixelsHigh)\n".data(using: .utf8)!)
            }
            exit(0)
        }

        if CommandLine.arguments.contains("--helpshot") {
            let controller = HelpWindowController()
            guard let window = controller.window, let content = window.contentView else { exit(1) }
            let view = (content as? NSScrollView)?.documentView ?? content
            view.layoutSubtreeIfNeeded()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
            view.cacheDisplay(in: view.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                let path = screenshotPath(default: "/tmp/padlink_help.png")
                try? data.write(to: URL(fileURLWithPath: path))
                FileHandle.standardOutput.write("截图已写入 \(path) 尺寸 \(rep.pixelsWide)x\(rep.pixelsHigh)\n".data(using: .utf8)!)
            }
            exit(0)
        }

        if CommandLine.arguments.contains("--donateshot") {
            let controller = DonateWindowController()
            guard let window = controller.window, let content = window.contentView else { exit(1) }
            let view = (content as? NSScrollView)?.documentView ?? content
            view.layoutSubtreeIfNeeded()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
            view.cacheDisplay(in: view.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                let path = screenshotPath(default: "/tmp/padlink_donate.png")
                try? data.write(to: URL(fileURLWithPath: path))
                FileHandle.standardOutput.write("截图已写入 \(path) 尺寸 \(rep.pixelsWide)x\(rep.pixelsHigh)\n".data(using: .utf8)!)
            }
            exit(0)
        }

        if CommandLine.arguments.contains("--autologinprobe") {
            let text = "FileVault 开着：\(AutoLogin.fileVaultOn)\n配置账户：\(AutoLogin.configuredUser ?? "无")\n密码副本：\(AutoLogin.hasPasswordCopy)\n状态：\(AutoLogin.statusText)\n"
            FileHandle.standardOutput.write(text.data(using: .utf8)!)
            exit(0)
        }

        if CommandLine.arguments.contains("--autologinshot") {
            let controller = AutoLoginWindowController()
            guard let window = controller.window, let content = window.contentView else { exit(1) }
            let view = (content as? NSScrollView)?.documentView ?? content
            view.layoutSubtreeIfNeeded()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
            view.cacheDisplay(in: view.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                let path = screenshotPath(default: "/tmp/padlink_autologin.png")
                try? data.write(to: URL(fileURLWithPath: path))
                FileHandle.standardOutput.write("截图已写入 \(path) 尺寸 \(rep.pixelsWide)x\(rep.pixelsHigh)\n".data(using: .utf8)!)
            }
            exit(0)
        }

        // 自检：窗口摆到哪块屏了（跟随鼠标那块，不是主屏）
        if CommandLine.arguments.contains("--windowpos") {
            let controller = SettingsWindowController(onExportDiagnostics: nil, onShowOnboarding: nil)
            guard let w = controller.window else { exit(1) }
            let center = NSPoint(x: w.frame.midX, y: w.frame.midY)
            print("鼠标=\(Int(NSEvent.mouseLocation.x)),\(Int(NSEvent.mouseLocation.y))  设置窗=\(Int(w.frame.minX)),\(Int(w.frame.minY)) \(Int(w.frame.width))x\(Int(w.frame.height))")
            for (i, s) in NSScreen.screens.enumerated() {
                print("屏#\(i) \(s.localizedName) frame=\(Int(s.frame.minX)),\(Int(s.frame.minY)) \(Int(s.frame.width))x\(Int(s.frame.height)) 含鼠标=\(NSMouseInRect(NSEvent.mouseLocation, s.frame, false)) 含窗口中心=\(NSMouseInRect(center, s.frame, false))")
            }
            exit(0)
        }

        // 自检：把设置窗口截图存盘，用于核对排版有没有被截断
        // 自检：把首次引导窗按「全新首装、三项都未完成」的灰态截图（不走实时探测）
        if CommandLine.arguments.contains("--onboardfreshshot") {
            let controller = FirstRunWindowController(onAllDone: {})
            controller.mockState = (trusted: false, connected: false, plugged: false, login: .off)
            controller.refresh()
            guard let window = controller.window, let content = window.contentView else { exit(1) }
            content.layoutSubtreeIfNeeded()
            guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { exit(1) }
            content.cacheDisplay(in: content.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                let path = screenshotPath(default: "/tmp/padlink_onboard_fresh.png")
                try? data.write(to: URL(fileURLWithPath: path))
                FileHandle.standardOutput.write("截图已写入 \(path) 尺寸 \(rep.pixelsWide)x\(rep.pixelsHigh)\n".data(using: .utf8)!)
            }
            exit(0)
        }

        // 自检：把首次引导窗搭一遍并截图
        if CommandLine.arguments.contains("--onboardshot") {
            let controller = FirstRunWindowController(onAllDone: {})
            guard let window = controller.window, let content = window.contentView else { exit(1) }
            content.layoutSubtreeIfNeeded()
            guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { exit(1) }
            content.cacheDisplay(in: content.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                let path = screenshotPath(default: "/tmp/padlink_onboard.png")
                try? data.write(to: URL(fileURLWithPath: path))
                FileHandle.standardOutput.write("截图已写入 \(path) 尺寸 \(rep.pixelsWide)x\(rep.pixelsHigh)\n".data(using: .utf8)!)
            }
            // 模拟「人点了红叉」：先显示再关，验证 didOnboard 会被写进设置
            Store.shared.mutate { $0.didOnboard = false }
            controller.showWindow(nil)
            window.close()
            let remembered = Store.shared.settings.didOnboard
            FileHandle.standardOutput.write("关窗后 didOnboard=\(remembered)\n".data(using: .utf8)!)
            exit(remembered ? 0 : 1)
        }

        if CommandLine.arguments.contains("--settingsshot") {
            let controller = SettingsWindowController(onExportDiagnostics: nil, onShowOnboarding: nil)
            guard let window = controller.window, let content = window.contentView else {
                exit(1)
            }
            // 拍整窗（左栏 + 全量滚动内容），而不是只拍可视区域
            if let doc = firstScrollView(in: content)?.documentView {
                content.frame = NSRect(x: 0, y: 0, width: content.frame.width, height: doc.frame.height)
            }
            content.layoutSubtreeIfNeeded()
            guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { exit(1) }
            content.cacheDisplay(in: content.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                let path = screenshotPath(default: "/tmp/padlink_settings.png")
                try? data.write(to: URL(fileURLWithPath: path))
                FileHandle.standardOutput.write("截图已写入 \(path) 尺寸 \(rep.pixelsWide)x\(rep.pixelsHigh)\n".data(using: .utf8)!)
            }
            exit(0)
        }

        // 自检：把设置窗口搭一遍，打印窗口与滚动内容尺寸（不显示窗口）
        if CommandLine.arguments.contains("--settingstest") {
            let controller = SettingsWindowController(onExportDiagnostics: nil, onShowOnboarding: nil)
            var text = ""
            if let window = controller.window {
                text += "窗口内容尺寸: \(window.contentView?.frame.size ?? .zero)\n"
                if let scroll = firstScrollView(in: window.contentView ?? NSView()),
                   let doc = scroll.documentView {
                    text += "滚动内容高度: \(doc.frame.height)，可视高度: \(scroll.frame.height)\n"
                    text += "可垂直滚动: \(doc.frame.height > scroll.frame.height)\n"
                }
            }
            text += "可重映射功能数: \(ShortcutAction.allCases.count)：\(ShortcutAction.allCases.map { $0.title }.joined(separator: "、"))\n"
            FileHandle.standardOutput.write(text.data(using: .utf8)!)
            exit(0)
        }

        // 自检：量出设置窗内容高度 / 视口高度 / 最后子视图底缘，定位底部多余滚动或截断
        if CommandLine.arguments.contains("--settingsheight") {
            let controller = SettingsWindowController(onExportDiagnostics: nil, onShowOnboarding: nil)
            FileHandle.standardOutput.write(controller.debugLayoutReport().data(using: .utf8)!)
            exit(0)
        }

        // 自检：直接弹出首次启动的权限说明框，用于核对文案与开关是否好读（需手动关掉窗口）
        if CommandLine.arguments.contains("--onboard") {
            showFirstRunOnboarding()
            exit(0)
        }

    }

    /// 第 3 段：菜单栏图标、菜单、首次启动的权限引导
    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = menuBarIcon(state: .disconnected)
            button.imagePosition = .imageLeading
        }
        menu.delegate = self
        statusItem.menu = menu
        statusItem.button?.toolTip = appVersionText()

        // 首次启动的权限引导：只在没授权且没弹过时弹一次
        if !Privacy.accessiblityTrusted && !Store.shared.settings.didOnboard {
            DispatchQueue.main.async { [weak self] in self?.showFirstRunOnboarding() }
        } else {
            // 引导没弹时，稍等一下再问安装包清理，别和菜单栏初始化抢窗口
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.offerInstallerCleanupIfNeeded()
            }
        }
    }

    /// 屏幕可见后再问清理，且别在连接收尾的当下抢主循环（1.8.49）
    private func scheduleInstallerCleanupOffer() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.offerInstallerCleanupIfNeeded()
        }
    }

    /// 安装完第一次从 /Applications 启动时，安装包往往还挂在 Finder 里。
    /// macOS 现在不会在“拖进去”或“推出”时弹「移到废纸篓」，所以这里主动问一次：
    /// 只清理明确挂着的 PadLink 卷和它对应的 .dmg，用户点「稍后」就绝不动文件。
    private func offerInstallerCleanupIfNeeded() {
        guard !Store.shared.settings.didOfferInstallerCleanup else { return }
        guard Bundle.main.bundleURL.standardizedFileURL.path == "/Applications/PadLink.app" else { return }
        let installers = mountedPadLinkInstallers()
        guard !installers.isEmpty else { return }

        // 无头启动时只有虚拟屏，用户看不到任何窗口；模态框会把 USB 轮询和全局快捷键一起堵住，
        // 表现就是“插线、按键都没反应”。等 iPad 或真实屏可见后再问，别在只有虚拟屏时弹。
        guard hasIPadScreen() || hasRealDisplay() else {
            log("安装包清理提示延后：当前只有虚拟屏，没有可见屏幕")
            return
        }

        // 先记账再弹：窗口被系统挡住、用户没点，也不该每次启动都再弹一遍。
        Store.shared.mutate { $0.didOfferInstallerCleanup = true }

        let names = installers.map { URL(fileURLWithPath: $0.imagePath ?? $0.volumePath).lastPathComponent }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = installers.count == 1 ? "安装包还挂着，要清理吗？" : "还有 \(installers.count) 个安装包挂着，要清理吗？"
        alert.informativeText = "PadLink 已经装进「应用程序」。先卸载安装卷，再把下载的 .dmg 移到废纸篓，Finder 左侧就不会一直挂着 PadLink。\n第一次清理时，macOS 会问一次是否允许 PadLink 访问「下载」文件夹；允许后才能把 dmg 移到废纸篓。\n\n" + names.joined(separator: "\n")
        alert.addButton(withTitle: "退出并移到废纸篓")
        alert.addButton(withTitle: "稍后")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            cleanMountedInstallers(installers)
        }
    }

    private func cleanMountedInstallers(_ installers: [MountedPadLinkInstaller]) {
        var failures: [String] = []
        for installer in installers {
            if let failure = detachInstallerVolume(installer.volumePath) {
                failures.append(failure)
                continue
            }
            guard let imagePath = installer.imagePath, imagePath.lowercased().hasSuffix(".dmg") else { continue }
            do {
                try FileManager.default.trashItem(at: URL(fileURLWithPath: imagePath), resultingItemURL: nil)
                log("安装包清理：已退出并移到废纸篓 \(imagePath)")
            } catch {
                failures.append("移到废纸篓失败：\(imagePath)")
            }
        }
        if !failures.isEmpty {
            log("安装包清理未完成：\(failures.joined(separator: "；"))")
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "有安装包没清理完"
            alert.informativeText = failures.joined(separator: "\n") + "\n\n可以在 Finder 左侧手动点 ⏏ 推出，再把 .dmg 拖进废纸篓。"
            alert.addButton(withTitle: "知道了")
            alert.runModal()
        }
    }

    /// 先确认卷真的没了，再动 .dmg。`hdiutil detach` 返回 0 后卷偶尔还会迟一拍，
    /// 这时把 dmg 丢进废纸篓，恢复出来的文件就会因为旧卷还挂着而双击没反应。
    private func detachInstallerVolume(_ volumePath: String) -> String? {
        guard isVolumeMounted(volumePath) else { return nil }
        if runHdiutilDetach(volumePath, force: false) {
            if waitUntilUnmounted(volumePath, timeout: 2.0) {
                log("安装包清理：已卸载 \(volumePath)")
                return nil
            }
        } else {
            log("安装包清理：普通卸载失败，尝试强制卸载 \(volumePath)")
        }
        if runHdiutilDetach(volumePath, force: true) {
            if waitUntilUnmounted(volumePath, timeout: 2.0) {
                log("安装包清理：已强制卸载 \(volumePath)")
                return nil
            }
        }
        if !isVolumeMounted(volumePath) { return nil }
        return "退出失败：\(volumePath)"
    }

    private func isVolumeMounted(_ volumePath: String) -> Bool {
        let target = URL(fileURLWithPath: volumePath).standardizedFileURL.path
        let mounted = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil) ?? []
        return mounted.contains { $0.standardizedFileURL.path == target }
    }

    private func waitUntilUnmounted(_ volumePath: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !isVolumeMounted(volumePath) { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return !isVolumeMounted(volumePath)
    }

    @discardableResult
    private func runHdiutilDetach(_ volumePath: String, force: Bool) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = force ? ["detach", "-force", volumePath] : ["detach", volumePath]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            log("安装包清理：启动 hdiutil 失败 \(error)")
            return false
        }
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if process.terminationStatus != 0 {
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            log("安装包清理：hdiutil detach \(force ? "强制" : "普通") 失败：\(trimmed)")
            return false
        }
        return true
    }

    /// 第 4 段：读初始 iPad 状态，定屏幕拓扑，需要时清掉镜像
    private func restoreInitialState() {
        lastIPadOnUSB = SystemProbe.hasIPadOnUSB(matching: Store.shared.settings.ipadName,
                                                sidecarNames: controller.apiDeviceNames())
        // 带 USB 重启时，系统常常还没把 iPad 枚举到 IORegistry；
        // 有线位只用来提示「这次开机像是有线」，不写成已插 USB：
        // 否则真实枚举晚 1–2 秒时，下一轮轮询会把「还没枚举」误判成拔线（1.8.25）。
        if !lastIPadOnUSB, launchedDuringBoot,
           controller.isWiredStatus(ipadName: Store.shared.settings.ipadName) {
            startupWiredHintAt = Date()
            log("启动阶段：USB 还没枚举，但随航有线位为真；先按有线等待枚举，不当作插线")
        }
        let usbSnapshot = SystemProbe.usbDevices()
            .map { "\($0.name)[vendor=\($0.vendorID.map { String($0) } ?? "-"),product=\($0.productID.map { String($0) } ?? "-"),serial=\($0.serial ?? "-")]" }
            .joined(separator: " | ")
        log("启动 USB 清单：\(usbSnapshot.isEmpty ? "空" : usbSnapshot)")
        if lastIPadOnUSB, launchedDuringBoot {
            startupUSBDetectedAt = Date()
            startupUSBPending = true
            log("Mac 启动阶段初始 USB：首次拔线走短暂回连接收提示")
        }
        lastObservedAutoConnect = Store.shared.settings.autoConnect
        lastConnected = SystemProbe.hasIPadDisplay(matching: Store.shared.settings.ipadName)
        if lastConnected {
            adoptActiveIPad(name: Store.shared.settings.ipadName)
        }
        log("初始状态：iPad 屏在位=\(lastConnected)，iPad 在 USB=\(lastIPadOnUSB)")

        // 屏幕拓扑：有真实屏就绝不打扰；一块都没有就自动撑起虚拟屏并连 iPad
        if Store.shared.settings.headlessMode && hasRealDisplay() {
            log("已有真实显示器，跳过虚拟屏，恢复普通模式")
            Store.shared.mutate { $0.headlessMode = false }
        }
        // 开机首轮不做 6 秒防抖：早 6 秒判断，就能早 6 秒连上
        syncDisplayTopology("启动", skipSettle: true)
        // 宽限期结束后立刻再看一眼，别让「真没外接屏」的开机干等下一轮 3 秒轮询
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            self?.syncDisplayTopology("启动宽限期结束", skipSettle: true)
        }
        syncSleepGuard()
        if lastConnected {
            // 启动时确保 iPad 是第二块屏（不是镜像）
            clearMirrorIfNeeded()
        }
        refreshUI()

    }

    /// 防熄屏的唯一开关入口：只有“已连接 + 设置开着”才保持断言，任何一个不满足就立刻释放。
    private func syncSleepGuard() {
        if lastConnected && Store.shared.settings.preventSleep {
            sleepGuard.start()
        } else {
            sleepGuard.stop()
        }
    }

    /// 第 5 段：USB/屏幕轮询、弹窗守望、Wi-Fi 发现、触发角、开机补连
    private func startBackgroundServices() {
        usbPollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.pollUSB()
            self?.usbWaitGuard()   // USB 在位却一直没屏：自己补连（1.8.32 修）
        }
        // 启动时 iPad 可能已经插在 USB 上——那不是“接入事件”，轮询看不到状态变化，
        // 所以单独补一次检查，避免“线明明插着却一直不连”
        // 先抢在 1 秒内查一次（多数情况屏已挂着，这一步直接确认即可），
        // 4/10/20 秒再补三次：开机阶段 iPad 往往还没解锁，USB 要等十来秒才枚举出来
        for delay in [1.0, 4.0, 10.0, 20.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.connectIfIPadOnUSBAtLaunch()
            }
        }
        // 常驻守望：系统的「无法连接 iPad／设备已断开」提示窗一冒出来就按掉
        alertWatchdogTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: true) { _ in
            DispatchQueue.global(qos: .utility).async { SystemAlertMute.closeAlertWindows() }
        }

        screenPollTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.pollScreen()
        }
        startPermissionAudit()
        NotificationCenter.default.addObserver(forName: .settingsChanged, object: nil, queue: .main) { [weak self] _ in
            self?.syncGlobalHotKeys()
            self?.syncNetworkBrowser(connected: self?.lastConnected ?? false)
            self?.applyHotCorner()
            self?.reconcileHeadless()
            self?.reconcileMirror()
            self?.reconcileHeadlessMacBook()
            self?.syncSleepGuard()
            // 线已经插着、用户才把“自动连接”打开：轮询看不到 onUSB 变化，这里补一次。
            let auto = Store.shared.settings.autoConnect
            if self?.lastObservedAutoConnect != auto {
                self?.lastObservedAutoConnect = auto
                if auto {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                        self?.connectIfIPadOnUSBAtLaunch()
                    }
                }
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.syncDisplayTopology("显示器变化")
        }
        networkBrowser.onChange = { [weak self] in
            guard let self else { return }
            // 只在「有没有发现 iPad」这个结论变化时写一行；Bonjour 一秒能回调好几次，
            // 逐条打印会把日志刷成 13% 的噪声
            let found = self.ipadVisibleOnWiFi(matching: Store.shared.settings.ipadName)
            if found != self.lastBrowserHadIPad {
                self.lastBrowserHadIPad = found
                let evidence = self.wifiIPadEvidence(matching: Store.shared.settings.ipadName)
                log("Wi-Fi \(found ? "发现 iPad" : "暂时没发现 iPad")：\(evidence ?? self.networkBrowser.summary)")
            }
            self.refreshUI()
            self.maybeAutoConnectWiFi()
        }
        // 先不开探测：等第一次拓扑轮询按「没连上且没有真实屏」来决定，
        // 免得开机白扫 3 秒 Bonjour（有外接屏时根本用不到）
        browserRunning = false
        applyHotCorner()

        // 上面那轮「启动补连」已经覆盖「开机时 iPad 已插线」，
        // 这里不再另开一路：两路并发会把系统刚建的会话顶掉（1.5.20 合并）
    }


    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // 比 applicationWillTerminate 更早到：先把「别再重排屏幕」的闸门关上（1.7.19）
        isTerminating = true
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        isTerminating = true
        usbPollTimer?.invalidate(); usbPollTimer = nil
        screenPollTimer?.invalidate(); screenPollTimer = nil
        alertWatchdogTimer?.invalidate(); alertWatchdogTimer = nil
        permissionTimer?.invalidate(); permissionTimer = nil
        // 先记下退出原因：下次「怎么又断了」能一眼看出来是点退出、安装更新还是系统注销
        let reason: String
        if quitFromMenu {
            reason = "菜单「退出 PadLink」"
        } else if padLinkFlagExists("padlink-installing.flag") {
            reason = "安装脚本覆盖更新"
        } else {
            reason = "系统注销/关机或外部请求（AppleScript quit、kill）"
        }
        Log.shared.writeSync("收到退出：\(reason)，退出时 iPad 屏在位：\(hasIPadScreen())，屏幕数：\(NSScreen.screens.count)")
        UserDefaults.standard.set(false, forKey: "padlinkRunning")
        sleepGuard.stop()
        mask.hide()
        networkBrowser.stop()
        // 退出途中随航会话已结束，取消镜像必然失败：静默处理，别在日志里留一条像错误的东西
        VirtualDisplayManager.shuttingDown = true
        if let screen = DisplayUtil.sidecarScreen() {
            virtualDisplay.unmirror(display: DisplayUtil.displayID(of: screen))
        }
        virtualDisplay.destroy()
    }

    // MARK: 性能：Wi-Fi 探测按需启停

    /// Wi-Fi 探测只在「还没连上」时才有意义：连着的时候一直浏览 Bonjour 是白烧 CPU 和网络
    private var browserRunning = true

    private func syncNetworkBrowser(connected: Bool) {
        // 有外接屏时不扫 Wi-Fi：这套逻辑本来就不会在有真实屏时走 Wi-Fi 自动连（见 scheduleWiFiRetry），
        // 扫了纯属白烧 CPU 和网络，还会刷日志
        // USB 连着时也保持 Bonjour 探测：拔线那一刻才有新鲜的 Wi‑Fi 证据，
        // 不用等浏览器重新启动、更不会只拿旧的随航设备列表去撞超时。
        let keepForUnplug = lastIPadOnUSB && !hasRealDisplay()
        let forceWiFi = Store.shared.settings.headlessMacBookMode
        let shouldRun = autoConnectWiFiAllowed && (!hasRealDisplay() || forceWiFi)
            && (!connected || keepForUnplug)
        guard shouldRun != browserRunning else { return }
        browserRunning = shouldRun
        if shouldRun {
            networkBrowser.start()
            log("Wi-Fi 探测已恢复（当前未连接，继续找 iPad）")
        } else {
            networkBrowser.stop()
            log(connected ? "Wi-Fi 探测已暂停（已连上，不必再找）" : "Wi-Fi 探测已暂停（有外接屏，不走 Wi-Fi 连接）")
        }
    }

    /// Bonjour 的 CLink-哈希不能区分设备；额外用随航自己的设备列表兜底，
    /// 两个来源都只认「名字像 iPad / 设置里的设备名」，不再把任意苹果设备当 iPad（1.7.18 修）
    private func wifiIPadEvidence(matching name: String) -> String? {
        if networkBrowser.hasIPad(matching: name) {
            return "Bonjour 名字命中 iPad"
        }
        let target = DeviceName.normalized(name)
        for raw in controller.apiDeviceNames() {
            let n = DeviceName.normalized(raw)
            if n.contains("ipad") || (!target.isEmpty && n.contains(target)) {
                return "随航设备列表：\(raw)"
            }
        }
        // 改过名（如「哈哈哈」）时接口里可能一台都不含 ipad；只有一台就认它是 iPad。
        // 两台以上仍然不猜，留给多设备列表功能。
        if let only = controller.soleDeviceName() {
            return "随航设备列表：\(only)（唯一设备）"
        }
        return nil
    }

    private func ipadVisibleOnWiFi(matching name: String) -> Bool {
        wifiIPadEvidence(matching: name) != nil
    }

    // MARK: 轮询

    /// 启动时若 iPad 已经在 USB 上，也要发起一次连接（插着线就是明确意图）
    /// 不区分有没有外接屏：两种情况都连——有外接屏时 iPad 当第二块屏，没有时它当唯一一块屏
    private func connectIfIPadOnUSBAtLaunch() {
        let name = activeIPadName ?? Store.shared.settings.ipadName
        guard SystemProbe.hasIPadOnUSB(matching: name, sidecarNames: controller.apiDeviceNames()) else { return }
        // 启动补查看到 USB 就是硬证据：立刻把状态、暂停和退避都拉回「插着线」，
        // 别让前面 2 秒轮询先判的「拔线」把这次连接挡住（1.8.5）
        if !lastIPadOnUSB || cableUnplugPause {
            lastIPadOnUSB = true
            cableUnplugPause = false
            reconnectAttempts = 0
            wifiRetryAttempts = 0
            unplugCleanupGeneration += 1
            log("启动补查确认 iPad 在 USB：USB 优先，解除拔线暂停")
        }
        guard autoConnectWiredAllowed, !userRequestedDisconnect else {
            log("启动时 iPad 在 USB，但自动连接关闭或已手动断开，跳过")
            return
        }
        guard !SystemProbe.hasIPadDisplay(matching: name), !isConnecting else { return }
        // 启动时没有真实屏、虚拟屏也还没建：随航会话没有落脚点，先连会「屏刚出现又被拆掉」。
        // 只按 1.8.0 的无头启动路径，等虚拟屏建好后的 4/10 秒补连再发起；有真实屏不受影响。
        if !hasRealDisplay() && !virtualDisplay.isActive {
            if !loggedLaunchFootholdSkip {
                loggedLaunchFootholdSkip = true
                log("启动时没有真实屏、虚拟屏还没建：先等虚拟屏落脚，暂不发起连接")
            }
            return
        }
        // 重连队列已经接管就别再插一脚：两路并发会把系统正在建的会话顶掉
        guard reconnectAttempts == 0 else { return }
        // 1 秒那次已经发起过就别在 4 秒时再抢一次
        if Date().timeIntervalSince(lastAttemptAt) < 3.0 {
            log("启动补连：刚已发起过，跳过这次重复")
            return
        }
        log("启动时 iPad 已在 USB（\(hasRealDisplay() ? "有外接屏，iPad 当第二块屏" : "没有外接屏，iPad 当唯一屏幕")），补发起连接")
        performConnect(trigger: "启动时已在 USB", silent: true, anyUSB: true)
    }

    /// USB 明明在位、iPad 屏却一直没到：隔一会儿自己补一次连接。
    /// 以前只有“插线那一刻”的一次尝试，那次若被“正在连接”挡掉就再没人接手，
    /// Wi‑Fi 补连又因为有 USB 一直让路，于是界面永远停在“没连上”（1.8.32 修）。
    private func usbWaitGuard() {
        guard lastIPadOnUSB, !lastConnected, !isConnecting else { return }
        let settings = Store.shared.settings
        guard autoConnectWiredAllowed, !userRequestedDisconnect, !cableUnplugPause else { return }
        guard !hasIPadScreen(), !hasRealDisplay() || settings.headlessMacBookMode else { return }
        let name = activeIPadName ?? settings.ipadName
        guard SystemProbe.hasIPadOnUSB(matching: name, sidecarNames: controller.apiDeviceNames()) else { return }
        // 首次 8 秒、第二次 20 秒、之后 60 秒；连撞 5 次还不行就放慢到 3 分钟，
        // 免得系统每 60 秒闪一次「无法连接」，人看着烦（1.8.32）
        let wait: TimeInterval = usbWaitAttempts == 0 ? 8
            : (usbWaitAttempts == 1 ? 20 : (usbWaitAttempts < 5 ? 60 : 180))
        if let last = lastUSBWaitAttemptAt, Date().timeIntervalSince(last) < wait { return }
        lastUSBWaitAttemptAt = Date()
        usbWaitAttempts += 1
        log("USB 在位但屏还没到，补一次连接（第 \(usbWaitAttempts) 次）")
        performConnect(trigger: "USB 在位补连", silent: true, anyUSB: true)
    }

    private func pollUSB() {
        let name = activeIPadName ?? Store.shared.settings.ipadName
        let onUSB = SystemProbe.hasIPadOnUSB(matching: name, sidecarNames: controller.apiDeviceNames())
        // 只在“刚开机、还没认到 USB、也没消费过启动标记”时，才允许读一次有线位。
        // 正常插拔/拔线之后一律不走这条，避免 0x4 拔线后不归零导致反复误认。
        if !onUSB, !lastIPadOnUSB, launchedDuringBoot, !startupUSBWindowUsed,
           Date().timeIntervalSince(appStartedAt) < 600,
           controller.isWiredStatus(ipadName: name) {
            // 只记提示，不改 lastIPadOnUSB；真实 USB 枚举后再进正常插线分支。
            if startupWiredHintAt == nil {
                startupWiredHintAt = Date()
                log("启动阶段：USB 还没枚举，但随航有线位为真；先按有线等待枚举，不当作插线")
            }
            return
        }
        if onUSB { startupWiredHintAt = nil }
        guard onUSB != lastIPadOnUSB else { return }

        if onUSB {
            lastIPadOnUSB = true
            log("检测到 iPad 接入 USB")
            syncNetworkBrowser(connected: lastConnected)   // USB 在位也预热 Bonjour，拔线收提示用
            if !startupUSBWindowUsed, startupUSBDetectedAt == nil,
               launchedDuringBoot, Date().timeIntervalSince(appStartedAt) < 600 {
                startupUSBDetectedAt = Date()
                startupUSBPending = true
                log("启动阶段检测到 USB：首次拔线走短暂回连接收提示")
            }
            usbInsertedAt = Date()
            usbWaitAttempts = 0
            lastUSBWaitAttemptAt = nil
            loggedUSBInsertPriority = false
            waitingSince = nil      // 插线是新一轮，橙点重新计 30 秒（1.5.24 修）
            cableUnplugPause = false
            unplugCleanupGeneration += 1   // 插回线：作废上一轮“回连接收提示”，别把新连接断掉
            connectGeneration += 1         // 插线是新意图：作废上一轮还在跑的自动连接/排队任务
            // 插回来当作新一轮：别让上次断线的退避把首次重试拖到 60 秒
            reconnectAttempts = 0
            busyAttempts = 0
            autoReconnectCapped = false
            wifiRetryAttempts = 0
            guard autoConnectWiredAllowed else {
                log("自动连接未开启，跳过")
                return
            }
            let insertGeneration = connectGeneration
            // 插上数据线本身就是「我想用副屏」的意思，所以解除之前「手动断开」的暂停：
            // 只点断开、不再插线，暂停照旧生效（1.5.22）
            if userRequestedDisconnect {
                userRequestedDisconnect = false
                log("插线视为想连，解除之前的「手动断开」暂停")
            }
            // 插上就开始盯着系统弹窗（连接过程与连上后都可能冒出来），见到就按掉
            let muteBefore = SystemAlertMute.snapshotPublic()
            DispatchQueue.global(qos: .utility).async {
                SystemAlertMute.dismissNew(before: muteBefore, seconds: 30)
            }
            // 给 USB 枚举 1.8 秒就发起，插上就想看到屏
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self, self.connectGeneration == insertGeneration, !self.userRequestedDisconnect else { return }
                // 旧连接可能还在收尾（isConnecting 为真）。从前这里直接 return，
                // 等于把这次连接丢掉了，之后没人接手 → 界面一直没连上（1.8.32 修）。
                // 改成有界等待：每 0.5 秒再看一眼，最多等 7 秒。
                func connectAfterIdle(_ remaining: Double) {
                    guard self.connectGeneration == insertGeneration, !self.userRequestedDisconnect else { return }
                    if self.isConnecting {
                        if remaining > 0 {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { connectAfterIdle(remaining - 0.5) }
                        } else {
                            log("插线后连接仍在收尾，交给 USB 兜底补连")
                        }
                        return
                    }
                    self.reconnectAttempts = 0
                    if SystemProbe.hasIPadDisplay(matching: name) {
                        log("插线后系统自己接上了，不用再发连接指令")
                        return
                    }
                    self.performConnect(trigger: "USB 接入", silent: true, anyUSB: true)
                }
                connectAfterIdle(7.0)
            }
        } else {
            lastIPadOnUSB = false
            usbWaitAttempts = 0
            lastUSBWaitAttemptAt = nil
            log("iPad 已从 USB 拔开")
            usbUnpluggedAt = Date()
            connectGeneration += 1   // 拔线是新意图：作废上一轮还在跑/排队的自动连接
            // 启动阶段第一次拔线就消费掉这个标记：之后正常插拔恢复原逻辑。
            let startupUnplug = startupUSBPending
            if startupUSBPending {
                startupUSBPending = false
                startupUSBWindowUsed = true
            }
            // 「拔线后保持断开」这条路上，如果开着自动锁屏，就在清理前先把黑幕铺上：
            // 别人拔线再插回，接回来也是锁定屏，不会直接亮桌面。
            if !hasRealDisplay(), !Store.shared.settings.headlessWiFiOnUnplug, !userRequestedDisconnect {
                autoLockBeforeDisconnectIfNeeded(logText: "拔 USB 后自动锁屏（仅 iPad 单屏）", ipadWasPresent: hasIPadScreen() || lastConnected)
            }
            // 无头模式下拔线：系统常把已经不能用的屏继续挂十几秒，画面先冻着。
            // 拔线是明确动作，这里主动查一下那块屏的活性，不活跃就直接改走 Wi-Fi，不等系统摘屏。
            if !hasRealDisplay(), Store.shared.settings.autoConnectWiFi, Store.shared.settings.headlessWiFiOnUnplug, !userRequestedDisconnect {
                unplugWiFiKicked = false
                let unplugGeneration = connectGeneration
                for delay in [0.0, 1.5, 3.0, 5.0] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self, self.connectGeneration == unplugGeneration, !self.userRequestedDisconnect else { return }
                        guard !self.unplugWiFiKicked, !self.isConnecting, !self.lastConnected else { return }
                        guard !self.hasRealDisplay() else { return }
                        guard let state = self.ipadScreenState() else { return }   // 屏已被摘掉，交给常规流程
                        if delay == 3.0 { log("拔线后 iPad 屏活性：\(state.text)") }   // 留一行证据，便于核对
                        guard !state.alive else { return }
                        self.unplugWiFiKicked = true
                        log("拔线后 iPad 屏已不活跃（\(state.text)），立刻改走 Wi-Fi 补连")
                        self.noRealDisplaySince = Date().addingTimeInterval(-7)   // 视为早已没有真实屏，跳过 6 秒观察窗
                        self.performConnect(trigger: "拔线后 Wi-Fi 补连", silent: true)
                    }
                }
            } else if !hasRealDisplay(), !Store.shared.settings.headlessWiFiOnUnplug, !userRequestedDisconnect {
                // 无头模式且用户关掉了「拔线后自动改用 Wi-Fi」：拔线就保持断开，让 iPad 能睡；
                // 插回线或点「立即连接」再恢复，避免自动重连把 iPad 叫醒。
                cableUnplugPause = true
                reconnectAttempts = 3
                wifiRetryAttempts = 3
                unplugCleanupGeneration += 1
                let cleanupGeneration = unplugCleanupGeneration
                if startupUnplug {
                    // 启动阶段首次拔线也走一次“短暂回连接收提示再断开”：
                    // 直接断开会让 iPad 停在「失去连接」等待页，收不掉。
                    // 只多这一次短回连，收完提示立刻断开，不保持 Wi‑Fi。
                    log("Mac 启动阶段拔线：先短暂回连接收提示，再断开")
                    startUnplugOverlayCleanup(ipadName: name, generation: cleanupGeneration)
                } else {
                    log("没接外接屏，拔线后保持断开（设置关闭，准备短暂回连接收提示后断开）")
                    startUnplugOverlayCleanup(ipadName: name, generation: cleanupGeneration)
                }
            }
            // 接 HDMI 外接屏时拔线＝你想用外接屏收工：不再走 Wi-Fi 自动补连
            if hasRealDisplay(), Store.shared.settings.keepWiFiOnUnplug, !userRequestedDisconnect {
                // 设置里勾了「拔线后仍用 Wi-Fi 连」：不置拔线暂停，让会话继续／掉了再补
                cableUnplugPause = false
                reconnectAttempts = 0
                wifiRetryAttempts = 0
                log("拔线后仍用 Wi-Fi 连接（设置开启）")
                if !SystemProbe.hasIPadDisplay(matching: name) {
                    let keepGeneration = connectGeneration
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                        guard let self, self.connectGeneration == keepGeneration else { return }
                        guard !self.isConnecting, !self.lastConnected else { return }
                        guard Store.shared.settings.keepWiFiOnUnplug, !self.userRequestedDisconnect else { return }
                        self.performConnect(trigger: "拔线后 Wi-Fi 连接（设置开启）", silent: true)
                    }
                }
            }
            if hasRealDisplay(), !Store.shared.settings.keepWiFiOnUnplug || userRequestedDisconnect {
                cableUnplugPause = true
                reconnectAttempts = 3
                wifiRetryAttempts = 3
                if userRequestedDisconnect {
                    log("有外接屏在，已手动断开；不再回连收提示")
                    if SystemProbe.hasIPadDisplay(matching: name) {
                        // 手动断开就是用户明确要收工，直接结束会话，不再回连打扰
                        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                            guard let self else { return }
                            let ok = self.disconnectActive(fallbackName: name) || self.controller.disconnectByKillingAgent()
                            log(ok ? "拔线：已断开随航，当前只用外接屏" : "拔线：尝试断开随航没成功")
                        }
                    }
                } else {
                    // 外接屏在也把 iPad 的「失去连接」等待页收掉：先短暂回连一次，
                    // 屏一出现就立刻断开，不保持 Wi‑Fi，用户不用去 iPad 上点「断开连接」。
                    log("有外接屏在，拔线后保持断开；先短暂回连接收 iPad 提示，再断开")
                    unplugCleanupGeneration += 1
                    startUnplugOverlayCleanup(ipadName: name, generation: unplugCleanupGeneration)
                }
            }
        }
    }

    /// 连上后活不过 3 秒的“假连接”计数，以及冷却截止时间。
    /// 两台机器同时连同一台 iPad 时会互相把对方顶掉，表现为一秒一秒反复连、
    /// 屏幕闪、系统弹窗刷屏；这时先停 30 秒，让对方先稳住。
    /// USB 兜底补连的次数与上次时间；连上、插拔线时清零（1.8.32）
    private var usbWaitAttempts = 0
    private var lastUSBWaitAttemptAt: Date?

    private var shortLivedConnects = 0
    private var connectedAt = Date.distantPast
    private var flapCooldownUntil = Date.distantPast

    private func pollScreen() {
        syncDisplayTopology("显示器变化")
        let connected = SystemProbe.hasIPadDisplay(matching: Store.shared.settings.ipadName)
        syncNetworkBrowser(connected: connected)
        guard connected != lastConnected else { return }
        lastConnected = connected
        log("随航状态变化：\(connected ? "已连接" : "已断开")")
        syncSleepGuard()
        if connected {
            clearMirrorIfNeeded()
            reconnectAttempts = 0
            wifiRetryAttempts = 0
            connectedAt = Date()
        } else {
            // 会话掉线：清掉本次会话留下的手动/强制布局标记，下次重连默认走扩展排列
            resetSessionLayoutFlags()
            // 刚连上不到 3 秒又被拆：多半是另一台设备把会话抢走了。
            // 手动断开不算被抢：不计短连计数，也不挂抢线冷却（否则手动快连快断两次会误压自动重连 30 秒）。
            if userRequestedDisconnect {
                shortLivedConnects = 0
            } else if Date().timeIntervalSince(connectedAt) < 3 {
                shortLivedConnects += 1
                if shortLivedConnects >= 2 {
                    shortLivedConnects = 0
                    flapCooldownUntil = Date().addingTimeInterval(30)
                    log("连续两次连上就被拆，先停 30 秒（多半是别的设备在抢这台 iPad）")
                }
            } else {
                shortLivedConnects = 0
            }
            let settings = Store.shared.settings
            if settings.autoReconnect && !userRequestedDisconnect && !multiSwitchInProgress {
                // 断开这一刻同步查 USB，别等 2 秒轮询：如果是拔线但 pollUSB 还没跑到，
                // 这里先按住，避免 autoReconnect 抢在拔线暂停之前把 Wi‑Fi 会话接回来（1.8.5）
                let name = activeIPadName ?? settings.ipadName
                if !hasRealDisplay(), !settings.headlessWiFiOnUnplug,
                   lastIPadOnUSB,
                   !SystemProbe.hasIPadOnUSB(matching: name, sidecarNames: controller.apiDeviceNames()) {
                    usbUnpluggedAt = Date()
                    cableUnplugPause = true
                    reconnectAttempts = 3
                    wifiRetryAttempts = 3
                    log("随航断开且 USB 已不在：按拔线处理，保持断开，不排自动重连")
                } else {
                    // 刚插线就掉：系统正在把会话从 Wi-Fi 切到 USB（会先拆再建）。
                    // 插线是明确意图，别退避 6 秒，1 秒就补
                    let justPlugged = lastIPadOnUSB && Date().timeIntervalSince(usbInsertedAt) < 30
                    // 拔线后短时间内掉线：人刚拔线、系统没自愈，也 1 秒就补。
                    // 窄边界：无外接屏、拔线用无线开关开、USB 已离开、距拔线 ≤10 秒；
                    // 待机掉线、被别的设备抢线仍 6 秒起步，避免变成高频重试
                    let justUnpluggedWiFi = !hasRealDisplay()
                        && settings.headlessWiFiOnUnplug
                        && Date().timeIntervalSince(usbUnpluggedAt) < 10
                        && !SystemProbe.hasIPadOnUSB(matching: name, sidecarNames: controller.apiDeviceNames())
                    scheduleReconnect(fast: justPlugged || justUnpluggedWiFi)
                }
            }
        }
        refreshUI()
    }

    /// 意外掉线后持续重试：先 6/11/16 秒，之后每 60 秒一次
    /// 但有上限：连续撞满 maxAutoReconnectAttempts 次就停，等 iPad 回到 USB/Wi-Fi 或用户手动点
    /// 「立即连接」再恢复——否则 iPad 关着 Wi-Fi/蓝牙时，系统每次失败都弹一个「无法连接」，
    /// 无限重试能把屏幕堆满（1.8.41）
    private func scheduleReconnect(fast: Bool = false) {
        guard !isConnecting, !userRequestedDisconnect, !multiSwitchInProgress else { return }
        // 接着外接屏拔了线：不再排重连，日志也不要写「计划第 N 次」
        guard !cableUnplugPause else { return }
        guard reconnectAttempts < Self.maxAutoReconnectAttempts else {
            if !autoReconnectCapped {
                autoReconnectCapped = true
                log("自动重连已连续失败 \(Self.maxAutoReconnectAttempts) 次，先停下；iPad 回到 USB/Wi-Fi 或点「立即连接」再继续")
            }
            return
        }
        // 刚连上就被顶掉（插线时系统自己那次连接和我们撞了）：2 秒就补，别让用户干等
        let justConnected = Date().timeIntervalSince(lastConnectAt) < 6
        // 退避：刚连上或系统没就绪 → 1 秒；前段 6/11/16/21/26 秒；之后才退到上限。
        // 插着线时上限压到 15 秒（USB 在位不可能误走 Wi-Fi，没必要让用户等 60 秒）
        let capped: Double = lastIPadOnUSB ? 15.0 : 60.0
        // 开机预热期、或无线仍看得到 iPad 时，多给几轮短间隔：系统随航服务刚把设备列出来
        // 就能立刻接上，别在设备已可达的窗口里干等 60 秒（1.8.57 修开机未自动连）
        let ipadOnWiFi = ipadVisibleOnWiFi(matching: Store.shared.settings.ipadName)
        let inBootWarmup = Date().timeIntervalSince(appStartedAt) < 90
        let fastAttemptCap = (inBootWarmup || ipadOnWiFi) ? 5 : 3
        var delay: Double
        if justConnected || fast {
            delay = 1.0
        } else if reconnectAttempts < fastAttemptCap {
            delay = 6.0 + Double(reconnectAttempts) * 5.0
        } else {
            delay = capped
        }
        // 冷却期内一律按剩余时间等，别一秒一秒地去撞
        if flapCooldownUntil > Date() { delay = max(delay, flapCooldownUntil.timeIntervalSinceNow) }
        reconnectAttempts += 1
        log("计划第 \(reconnectAttempts) 次自动重连，\(Int(delay)) 秒后")
        let generation = connectGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            guard !self.lastConnected, !self.isConnecting else { return }
            guard !self.userRequestedDisconnect, self.connectGeneration == generation else { return }
            guard !self.multiSwitchInProgress else { return }
            guard self.flapCooldownUntil <= Date() else { return }
            guard Store.shared.settings.autoReconnect else { return }
            guard !self.cableUnplugPause else { return }
            self.performConnect(trigger: "断线自动重连", silent: true)
        }
    }

    /// Wi-Fi 侧发现 iPad 后自动发起（默认关闭，避免误触发）
    private func maybeAutoConnectWiFi() {
        let settings = Store.shared.settings
        let found = ipadVisibleOnWiFi(matching: settings.ipadName)
        if !found {
            if lastIPadSeenOnWiFi {
                log("iPad 离开 Wi-Fi，补连计数清零")
            }
            lastIPadSeenOnWiFi = false
            wifiRetryAttempts = 0
            return
        }
        if !lastIPadSeenOnWiFi {
            lastIPadSeenOnWiFi = true
            wifiRetryAttempts = 0   // 重新出现，重新给三轮机会
            reconnectAttempts = 0   // iPad 回到 Wi-Fi：上一轮撞满上限的暂停也解除（1.8.41）
            autoReconnectCapped = false
        }
        scheduleWiFiRetry()
    }

    /// iPad 在 Wi-Fi 上但屏还没到位时，按 6/11/16 秒退避补连，最多 3 轮
    private func scheduleWiFiRetry() {
        let settings = Store.shared.settings
        guard autoConnectWiFiAllowed, !userRequestedDisconnect else { return }
        guard !cableUnplugPause else { return }
        // USB 在位（包括启动时的旧记录）时，Wi‑Fi 补连必须让路：
        // 否则会在 USB 还没枚举完的窗口里先连 Wi‑Fi，等 USB 出来再拆一次（1.8.5）
        guard !lastIPadOnUSB else {
            log("USB 在位，Wi-Fi 补连让路给 USB")
            return
        }
        guard !SystemProbe.hasIPadOnUSB(matching: settings.ipadName,
                                        sidecarNames: controller.apiDeviceNames()) else {
            log("USB 已枚举到，Wi-Fi 补连让路给 USB")
            return
        }
        guard !hasRealDisplay() || settings.headlessMacBookMode else { return }
        // 外接屏刚闪没的头 6 秒里 hasRealDisplay() 会短暂为 false，
        // 这时候不能当成“真的没有屏”去走 Wi-Fi 补连（否则又变成拔线偷偷走 Wi-Fi）
        if let since = noRealDisplaySince, Date().timeIntervalSince(since) < 6 {
            log("真实屏刚消失，未满 6 秒观察期，暂不做 Wi-Fi 补连")
            return
        }
        guard !lastConnected, !isConnecting, !wifiRetryPending else { return }
        guard !SystemProbe.hasIPadDisplay(matching: settings.ipadName) else { return }
        guard ipadVisibleOnWiFi(matching: settings.ipadName) else { return }
        guard wifiRetryAttempts < 3 else {
            log("补连已试满 3 轮仍未成功，暂停等待 iPad 重新出现")
            return
        }
        let delay = 6.0 + Double(wifiRetryAttempts) * 5.0
        wifiRetryAttempts += 1
        wifiRetryPending = true
        let generation = connectGeneration
        log("iPad 在 Wi-Fi 上（\(wifiIPadEvidence(matching: settings.ipadName) ?? "未知")），第 \(wifiRetryAttempts) 轮补连，\(Int(delay)) 秒后发起")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.wifiRetryPending = false
            guard !self.userRequestedDisconnect, self.connectGeneration == generation else { return }
            guard !self.isConnecting else { return }
            guard !self.hasRealDisplay() || Store.shared.settings.headlessMacBookMode else {
                log("真实屏已出现，撤销这次 Wi-Fi 补连")
                return
            }
            guard !SystemProbe.hasIPadDisplay(matching: Store.shared.settings.ipadName) else { return }
            self.performConnect(trigger: "Wi-Fi 就绪补连", silent: true)
            // 连接结果需要几秒才明朗，之后再判断是否继续补连
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                guard let self else { return }
                guard !self.userRequestedDisconnect, self.connectGeneration == generation else { return }
                guard !self.hasRealDisplay() || Store.shared.settings.headlessMacBookMode else { return }
                if !SystemProbe.hasIPadDisplay(matching: Store.shared.settings.ipadName) {
                    self.scheduleWiFiRetry()
                }
            }
        }
    }

    // MARK: 拔线后回连接收提示（无头开关关闭时）

    /// 直接拔线会让 iPad 停在「失去连接」等待页；Mac 单方面断开收不掉它。
    /// 这里先断开旧会话，再短暂回连一次，让 iPad 的提示收掉，然后立刻断开。
    private func startUnplugOverlayCleanup(ipadName: String, generation: Int) {
        let settings = Store.shared.settings
        guard settings.autoConnect, settings.autoConnectWiFi else {
            log("拔线：Wi-Fi 自动连接已关闭，无法回连接收提示；保持断开")
            return
        }
        log("拔线：先断开旧会话，准备短暂回连收提示")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let ok = self.disconnectActive(fallbackName: ipadName)
                || self.controller.disconnectByKillingAgent()
            if !ok { log("拔线：旧会话断开没成功，仍尝试回连") }
            DispatchQueue.main.async {
                guard self.unplugCleanupGeneration == generation else { return }
                self.waitOldScreenGone(ipadName: ipadName, generation: generation, tries: 0)
            }
        }
    }

    /// 旧屏要先从系统显示列表掉下去，performConnect 才不会误判“已经在用”而直接返回
    private func waitOldScreenGone(ipadName: String, generation: Int, tries: Int) {
        guard unplugCleanupGeneration == generation, cableUnplugPause, !userRequestedDisconnect else { return }
        if SystemProbe.hasIPadDisplay(matching: ipadName) {
            if tries >= 10 {
                log("拔线：旧屏迟迟没摘掉，放弃回连接收提示")
                unplugCleanupGeneration += 1   // 作废在途的后台重试，别让它兜底又接上
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.waitOldScreenGone(ipadName: ipadName, generation: generation, tries: tries + 1)
            }
            return
        }
        waitWiFiThenReconnect(ipadName: ipadName, generation: generation, tries: 0)
    }

    /// 恢复 1.8.13 之前的收提示节奏：只要 Wi-Fi 侧（Bonjour 或随航设备列表）
    /// 看得见 iPad，就立即短暂回连一次，收掉「失去连接」后再断开。
    /// 前提是 iPad 的 Wi-Fi 必须开着；关着时任何回连都收不掉提示。
    private func waitWiFiThenReconnect(ipadName: String, generation: Int, tries: Int) {
        guard unplugCleanupGeneration == generation, cableUnplugPause, !userRequestedDisconnect else { return }
        if lastIPadOnUSB {
            log("拔线：USB 已插回，取消回连清理")
            return
        }
        if ipadVisibleOnWiFi(matching: ipadName) {
            log("拔线：Wi-Fi 找到 iPad（\(wifiIPadEvidence(matching: ipadName) ?? "未知")），开始短暂回连接收提示")
            let shouldAbort = { [weak self] in
                guard let self else { return true }
                return self.unplugCleanupGeneration != generation || !self.cableUnplugPause || self.userRequestedDisconnect
            }
            // 只看“屏有没有出现过一次”：出现了，iPad 的等待页就被替换掉了，可以立刻收工。
            // 这样就不必等稳定屏，也就不会在 6 秒后再补发一次、多闪一下（1.8.33）
            watchTransientScreen(ipadName: ipadName, generation: generation, tries: 0)
            performConnect(trigger: "拔线后回连接收提示", silent: true, shouldAbort: shouldAbort)
            waitConnectedThenDisconnect(ipadName: ipadName, generation: generation, tries: 0)
            return
        }
        if tries >= 12 {
            log("拔线：Wi-Fi 没发现 iPad，保持断开")
            unplugCleanupGeneration += 1   // 作废在途的后台重试，别让它兜底又接上
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.waitWiFiThenReconnect(ipadName: ipadName, generation: generation, tries: tries + 1)
        }
    }

    /// 拔线收提示只需要 iPad 真的接上过一次——提示页已经被替换掉了。
    /// 不必等到稳定屏，也不必让接口在 6 秒后再补发一发（那一发就是第二次闪光，1.8.33 修）。
    /// 每 0.2 秒看一眼，见屏就作废本轮连接并主动断开。
    private func watchTransientScreen(ipadName: String, generation: Int, tries: Int) {
        guard unplugCleanupGeneration == generation, cableUnplugPause, !userRequestedDisconnect else { return }
        if SystemProbe.hasIPadDisplay(matching: ipadName) {
            log("拔线：屏出现过一次，提示已收，立刻断开")
            unplugCleanupGeneration += 1          // 作废还在跑的连接与它 6 秒后的补发
            let token = unplugCleanupGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.forceDisconnectForUnplug(ipadName: ipadName, token: token, tries: 0)
            }
            return
        }
        if tries >= 40 { return }                 // 8 秒没见到屏，交给后面的稳定判断
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.watchTransientScreen(ipadName: ipadName, generation: generation, tries: tries + 1)
        }
    }

    /// 回连成功后等 1 秒让 iPad 的等待页收掉，再走一次正常断开。
    /// 必须看真实屏，不能看 lastConnected：拔线瞬间 lastConnected 可能还是旧 USB 会话的 true，
    /// 会把“刚发出连接”误判成“回连成功”，1 秒就断掉，iPad 的等待页根本没被替换（1.8.6 实测）。
    private func waitConnectedThenDisconnect(ipadName: String, generation: Int, tries: Int) {
        guard unplugCleanupGeneration == generation, cableUnplugPause, !userRequestedDisconnect else { return }
        if SystemProbe.hasIPadDisplay(matching: ipadName) {
            log("拔线：回连成功，真屏已出现；1 秒后主动断开")
            // 这一轮回连只为收掉 iPad 上的提示。断开前先作废它自己的连接重试，
            // 否则 performConnect 6 秒后的第二发会把屏又接回来（1.7.23 实测）。
            unplugCleanupGeneration += 1
            let token = unplugCleanupGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.forceDisconnectForUnplug(ipadName: ipadName, token: token, tries: 0)
            }
            return
        }
        if tries >= 20 {
            log("拔线：回连没成功，保持断开（iPad 提示可能还在）")
            unplugCleanupGeneration += 1   // 作废在途的后台重试，别让它兜底又接上
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.waitConnectedThenDisconnect(ipadName: ipadName, generation: generation, tries: tries + 1)
        }
    }

    /// 拔线收提示后的强制断开：断开指令可能“返回成功但屏还在”，所以以屏实际消失为准。
    /// token 用来作废旧轮次；插回线、手动连接/断开都会换 token，不会再误断新会话。
    private func forceDisconnectForUnplug(ipadName: String, token: Int, tries: Int) {
        guard unplugCleanupGeneration == token, cableUnplugPause, !userRequestedDisconnect else {
            log("拔线：断开清理已被新意图取消")
            return
        }
        let ok = disconnectActive(fallbackName: ipadName)
            || controller.disconnectByKillingAgent()
        let gone = !SystemProbe.hasIPadDisplay(matching: ipadName)
        if gone {
            log("拔线：已收提示并断开（iPad 可以睡）")
            refreshUI()
            return
        }
        if tries >= 2 {
            log("拔线：保持断开失败，屏仍在（断开指令 ok=\(ok)）")
            refreshUI()
            return
        }
        log(ok
            ? "拔线：断开指令已发但屏还在，2 秒后再查"
            : "拔线：收提示后断开没成功，2 秒后再试")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.forceDisconnectForUnplug(ipadName: ipadName, token: token, tries: tries + 1)
        }
    }

    // MARK: 连接动作

    /// 让 activeIPadID 跟着实际连接的设备走。默认单 iPad、设置名和系统名都叫「iPad」时，
    /// 以前只在“名字不一样”或显式多 iPad 路径才写 ID，导致多 iPad 窗口永远看不到“已连接”。
    private func adoptActiveIPad(name: String) {
        activeIPadID = nil
        activeIPadName = name
        let devices = controller.apiDevices()
        let matches = devices.filter { DeviceName.matches($0.name, name) }
        // 同名只有一台才写 ID；两台同名时宁可不写，也不能猜错。
        if matches.count == 1 {
            activeIPadID = matches[0].id
            activeIPadName = matches[0].name
            autoFillIPadNameIfNeeded(actual: activeIPadName ?? name)
            return
        }
        // 接口还没列出这个名字时，只有一台设备也认它；两台以上不猜。
        if matches.isEmpty, let only = controller.soleDeviceName() {
            activeIPadName = only
            activeIPadID = devices.first(where: { DeviceName.matches($0.name, only) })?.id
        }
        autoFillIPadNameIfNeeded(actual: activeIPadName ?? name)
    }

    /// 首次连接时，只有“空值或默认 iPad”才自动预填；只做一次，之后绝不自动改
    private func autoFillIPadNameIfNeeded(actual: String) {
        let settings = Store.shared.settings
        guard !settings.ipadNameAutoFilled else { return }
        guard settings.multiIPad?.enabled != true else { return }
        guard let only = controller.soleDeviceName(),
              DeviceName.matches(only, actual) else { return }
        let current = settings.ipadName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard current.isEmpty || DeviceName.matches(current, "iPad") else { return }

        Store.shared.mutate { settings in
            settings.ipadNameAutoFilled = true
            if !DeviceName.matches(current, actual) {
                settings.ipadName = actual
            }
        }
        if DeviceName.matches(current, actual) {
            log("首次连接：iPad 名称已是「\(actual)」，记为已确认")
        } else {
            log("首次连接：iPad 名称自动填为「\(actual)」（原为默认/空）")
        }
    }

    /// 屏在位但 activeID 丢了（重启后、改名前）时，补一次身份；只补一次，不覆盖已知 ID。
    private func ensureActiveIPadIdentity() {
        guard hasIPadScreen() else { return }
        guard activeIPadID == nil else { return }
        // 改设置里的名字时，当前屏可能还是旧设备；接口唯一设备名比 activeIPadName 更可信。
        let name = controller.soleDeviceName() ?? activeIPadName ?? Store.shared.settings.ipadName
        adoptActiveIPad(name: name)
    }

    private func reloadMultiIPadWindow() {
        guard let window = multiIPadWindow else { return }
        ensureActiveIPadIdentity()
        let rows = multiIPadController.refreshKnown()
        window.reload(rows: rows,
                      activeID: hasIPadScreen() ? activeIPadID : nil,
                      preferredID: Store.shared.settings.multiIPad?.preferredIPadID,
                      enabled: multiIPadController.isEnabled)
    }

    /// 启动前 1.5 秒先看 USB：1.8.19 日志里第 3 秒先走 Wi‑Fi，
    /// API 报错后又去点菜单，USB 第 4 秒认出来却被这次 Wi‑Fi 连接卡住。
    /// 只留 1.5 秒短窗口，不做 4/20 秒长等待；没 USB 的开机走旧版立即 Wi‑Fi。
    private func holdWiFiForBootUSB(_ trigger: String) -> Bool {
        guard launchedDuringBoot, !lastIPadOnUSB,
              Date().timeIntervalSince(appStartedAt) < 0.5 else { return false }
        guard trigger.contains("Wi-Fi") || trigger.contains("WiFi")
                || trigger.contains("无真实屏") || trigger.contains("虚拟屏") else { return false }
        log("\(trigger)：启动前 0.5 秒先看 USB，暂不走 Wi‑Fi")
        return true
    }

    private func performConnect(trigger: String, silent: Bool = false, anyUSB: Bool = false,
                                targetID: String? = nil,
                                shouldAbort: (() -> Bool)? = nil) {
        // 用户手动断开后，所有自动路径（延迟重连、USB、Wi-Fi、无头补连）一律不准再发起
        guard !userRequestedDisconnect else {
            if !silent { log("\(trigger)：已手动断开，跳过连接") }
            return
        }
        if holdWiFiForBootUSB(trigger) { return }
        if shouldAbort?() == true { return }
        // 用户手动点连接＝明确意图：把撞满上限的暂停撤销，重新给满次数（1.8.41）
        if trigger.hasPrefix("手动") {
            reconnectAttempts = 0
            autoReconnectCapped = false
        }
        // 多 iPad 模式：自动路径先解析首选；没有首选且不是唯一设备就不猜。
        // 显式带 targetID 的点击/切换不走这里，避免把用户选择改回首选。
        var targetID = targetID
        if targetID == nil, multiIPadController.isEnabled {
            guard let target = multiIPadController.resolveTarget() else {
                log("多 iPad：没有首选且当前不是唯一设备（接口 \(multiIPadController.liveDevices().count) 台），自动连接跳过"
                    + (silent ? "" : "；请到「多 iPad 管理…」里选一台"))
                return
            }
            targetID = target.id
            activeIPadID = target.id
            activeIPadName = target.name
            log("多 iPad：自动选择「\(target.name)」")
        }
        if SystemProbe.hasIPadDisplay(matching: Store.shared.settings.ipadName) {
            // 已经作为显示器在用，直接安静退出：不弹窗、不打断
            adoptActiveIPad(name: activeIPadName ?? Store.shared.settings.ipadName)
            reloadMultiIPadWindow()
            if !silent { log("\(trigger)：iPad 已作为显示器在用，无需重复连接") }
            return
        }
        guard !isConnecting else {
            if !silent { log("\(trigger)：已有连接正在进行，跳过本次") }
            return
        }
        var ipadName = activeIPadName ?? Store.shared.settings.ipadName
        if anyUSB {
            switch controller.usbIPadCandidate() {
            case .unique(let name):
                ipadName = name
                activeIPadName = name
                activeIPadID = controller.apiDevices().first {
                    DeviceName.matches($0.name, name)
                }?.id
                let configured = Store.shared.settings.ipadName
                if name != configured {
                    log("USB 任意 iPad：本次连接「\(name)」（设置名「\(configured)」）")
                }
            case .ambiguous(let names):
                log("USB 任意 iPad：候选有 \(names.joined(separator: " / "))，无法确定是哪台，跳过自动连接")
                return
            case .none:
                log("USB 任意 iPad：随航接口还没列出可连设备，按当前名称「\(ipadName)」尝试")
            }
        }
        // 接口只有一台设备时，用它的真实名字，不管叫「iPad」还是「哈哈哈」。
        // 覆盖 USB 失败后的普通重连：否则重试会一直拿设置名去精确匹配，改名后永远连不上。
        if let only = controller.soleDeviceName(), !DeviceName.matches(only, ipadName) {
            ipadName = only
            activeIPadName = only
            activeIPadID = controller.apiDevices().first {
                DeviceName.matches($0.name, only)
            }?.id
            let configured = Store.shared.settings.ipadName
            if only != configured {
                log("接口唯一设备：本次连接「\(only)」（设置名「\(configured)」）")
            }
        }
        // 默认单 iPad 的常见路径：名字前后一样，也要把稳定 ID 记下来，
        // 否则多 iPad 管理窗会一直显示「连接」而不是「已连接」。
        if activeIPadID == nil, let only = controller.soleDeviceName() {
            activeIPadName = only
            activeIPadID = controller.apiDevices().first {
                DeviceName.matches($0.name, only)
            }?.id
        }
        isConnecting = true
        let attemptStartedAt = Date()
        lastAttemptAt = attemptStartedAt
        // 本次连接的代次：手动断开、手动连接、USB 插拔都会让它变旧，后台连接据此自行作废
        let generation = connectGeneration
        let abort = { [weak self] in
            guard let self else { return true }
            if shouldAbort?() == true { return true }
            return self.userRequestedDisconnect || self.connectGeneration != generation
        }
        if abort() {
            isConnecting = false
            if !silent { log("\(trigger)：连接意图已变化，取消本次") }
            return
        }

        guard controller.ensureAccessibility(prompt: !silent) else {
            isConnecting = false
            log("缺少辅助功能权限，取消连接")
            if silent {
                refreshUI()
                return
            }
            let alert = NSAlert()
            alert.messageText = "需要辅助功能权限"
            alert.informativeText = "macOS 没有公开的随航连接接口，PadLink 通过操作菜单栏「显示器」图标完成连接，因此需要辅助功能权限。\n\n请在 系统设置 → 隐私与安全性 → 辅助功能 中勾选 PadLink，然后重新点击「立即连接」。"
            alert.addButton(withTitle: "打开系统设置")
            alert.addButton(withTitle: "稍后")
            if alert.runModal() == .alertFirstButtonReturn {
                openAccessibilitySettings()
            }
            refreshUI()
            return
        }

        log("开始连接，触发原因：\(trigger)")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            // 菜单兜底：手动点连接总是放行；自动重连前两轮只走接口，第三轮起才允许菜单兜底，
            // 避免刚掉线就一遍遍弹屏幕镜像菜单。占用态在控制器里已直接走长冷却，不到这里。
            let outcome = self.controller.connect(ipadName: ipadName, deviceID: targetID ?? self.activeIPadID,
                                                       settleSeconds: self.lastIPadOnUSB ? 2.0 : 6.0,
                                                       menuFallback: !silent || self.reconnectAttempts >= 2,
                                                       shouldAbort: abort)
            // 连接期间线又插回来了、或用户已经按了断开：这轮不能再记成一次正常连接。
            if abort() {
                let cleanupCanceled = shouldAbort?() == true
                let usbBack = self.lastIPadOnUSB
                    && SystemProbe.hasIPadOnUSB(matching: ipadName, sidecarNames: self.controller.apiDeviceNames())
                DispatchQueue.main.async {
                    self.isConnecting = false
                    self.lastConnected = SystemProbe.hasIPadDisplay(matching: ipadName)
                    log(cleanupCanceled
                        ? (usbBack
                            ? "拔线清理已取消：USB 已插回，交给 USB 连接"
                            : "拔线清理轮次已结束，这轮连接不再继续")
                        : (self.userRequestedDisconnect
                            ? "连接已取消：用户手动断开"
                            : "连接已取消：新的连接动作接管"))
                    self.startPendingManualConnectIfNeeded()
                    self.refreshUI()
                }
                return
            }
            var success = false
            var failureText = ""

            switch outcome {
            case .connected:
                success = true
                // 连接时间统一在主线程收尾时写，避免后台线程碰 UI 状态（1.7.20）
            case .needsPermission:
                failureText = "缺少辅助功能权限"
            case .menuNotFound(let reason):
                failureText = reason
            case .deviceItemNotFound(let reason):
                failureText = reason
            case .busy(let reason):
                failureText = reason
                busyOutcome = true
            case .failed(let reason):
                failureText = reason
            }

            if success {
                // 连接指令发出去后，回到主线程异步确认屏是否真的挂上：
                // 不再用 main.sync 从后台卡主线程，主线程正忙时也不会把连接拖住（1.7.20）
                DispatchQueue.main.async {
                    self.confirmScreenThenFinish(
                        ipadName: ipadName, silent: silent, attemptStartedAt: attemptStartedAt,
                        abort: abort, sawScreen: false, stableSamples: 0, samples: 0)
                }
                return
            }
            DispatchQueue.main.async {
                self.finishConnectAttempt(
                    failureText: failureText, ipadName: ipadName,
                    silent: silent, attemptStartedAt: attemptStartedAt, abort: abort)
            }
        }
    }

    /// 连接成功后的屏确认：每 0.35 秒看一次，最多 10 次（约 4 秒）。
    /// 连续 2 次在位（约 0.7 秒）就算成功；“挂上又立刻消失”仍在这个窗口里抓得住。
    private func confirmScreenThenFinish(ipadName: String, silent: Bool, attemptStartedAt: Date,
                                         abort: @escaping () -> Bool, sawScreen: Bool,
                                         stableSamples: Int, samples: Int) {
        if abort() {
            finishConnectAttempt(failureText: "连接已取消", ipadName: ipadName,
                                 silent: silent, attemptStartedAt: attemptStartedAt, abort: abort)
            return
        }
        var saw = sawScreen
        var stable = stableSamples
        if SystemProbe.hasIPadDisplay(matching: ipadName) {
            saw = true
            stable += 1
            if stable >= 2 {
                finishConnectAttempt(failureText: "", ipadName: ipadName,
                                     silent: silent, attemptStartedAt: attemptStartedAt, abort: abort)
                return
            }
        } else if saw {
            log("屏挂上后又被拆掉，立刻重连")
            finishConnectAttempt(failureText: "屏挂上后又被拆掉", ipadName: ipadName,
                                 silent: silent, attemptStartedAt: attemptStartedAt, abort: abort)
            return
        }
        if samples + 1 >= 10 {
            let stillUp = SystemProbe.hasIPadDisplay(matching: ipadName)
            finishConnectAttempt(
                failureText: stillUp ? "" : "已发出连接指令，但系统没有出现 iPad 屏幕。请确认两台设备登录同一 Apple 账户并开启双重认证。",
                ipadName: ipadName, silent: silent, attemptStartedAt: attemptStartedAt, abort: abort)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.confirmScreenThenFinish(ipadName: ipadName, silent: silent,
                                          attemptStartedAt: attemptStartedAt, abort: abort,
                                          sawScreen: saw, stableSamples: stable, samples: samples + 1)
        }
    }

    /// 一轮连接的统一收尾：取消判断、更新状态、失败重连与 22 秒提示都在这里
    private func finishConnectAttempt(failureText: String, ipadName: String, silent: Bool,
                                      attemptStartedAt: Date, abort: @escaping () -> Bool) {
        // 主线程收尾时，用户的意图可能已经变了（手动断开、手动连接、插拔 USB）
        let aborted = abort()
        isConnecting = false
        lastConnected = SystemProbe.hasIPadDisplay(matching: ipadName)
        if aborted {
            log("连接收尾：已按最新意图取消")
            if userRequestedDisconnect && lastConnected {
                // 旧连接晚到，按断开意愿再收一次，别让 iPad 屏留在系统里
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    _ = self?.controller.disconnectByKillingAgent()
                }
            }
            startPendingManualConnectIfNeeded()
            refreshUI()
            return
        }
        if lastConnected {
            adoptActiveIPad(name: ipadName)
            reloadMultiIPadWindow()
            syncSleepGuard()
            clearMirrorIfNeeded()
            reconnectAttempts = 0
            busyAttempts = 0
            autoReconnectCapped = false
            headlessAttempts = 0
            usbWaitAttempts = 0
            lastUSBWaitAttemptAt = nil
            // 三套补连计数必须一起清零，否则下次掉线会误报「已试满 3 轮」（1.8.27 修）
            wifiRetryAttempts = 0
            // 不在这里清 userRequestedDisconnect：自动连接的成功不该撤销用户的「断开」意愿，
            // 解除只发生在插线或点「立即连接」时（1.5.24 修）
            lastConnectAt = Date()
            pendingManualAlert = nil
            log("随航连接成功")
            refreshUI()      // 立刻把图标点亮，别让绿点再等 3 秒轮询（1.5.26）
            // 启动时只有虚拟屏，清包提示会延后；iPad 一连上就重新问一次（1.8.49 修）
            scheduleInstallerCleanupOffer()
            // 连上之后系统还可能补弹一次“无法连接”，再守 5 秒
            DispatchQueue.global(qos: .utility).async { SystemAlertMute.dismissNew(seconds: 5) }
        } else {
            let text = failureText.isEmpty ? "系统没有出现 iPad 屏幕" : failureText
            log("连接失败：\(text)")
            // 失败后系统还会补一个「无法连接」提示窗，随手收掉；连不上时别让它们叠起来（1.8.41）
            DispatchQueue.global(qos: .utility).async { SystemAlertMute.dismissNew(seconds: 2) }
            log("连接失败：\(text)")
            // 失败后系统还会补一个「无法连接」提示窗，随手收掉；连不上时别让它们叠起来（1.8.41）
            DispatchQueue.global(qos: .utility).async { SystemAlertMute.dismissNew(seconds: 2) }
            // 失败就排队重试：手动点击也一样（实测手动那次常要两发才成，
            // 第一发被系统重建会话的过渡屏骗了）。冷静 1 秒再试，别一失败就弹窗。
            if busyOutcome {
                // 被占用：走 25 秒长冷却，最多 3 轮；不进普通短梯、也不碰菜单栏
                busyAttempts += 1
                if busyAttempts <= Self.maxBusyAttempts {
                    log("设备被占用，25 秒后再试（第 \(busyAttempts) 次）；插线或点「立即连接」可立即恢复")
                    let generation = connectGeneration
                    DispatchQueue.main.asyncAfter(deadline: .now() + 25.0) { [weak self] in
                        guard let self, !self.lastConnected, !self.isConnecting,
                              !self.userRequestedDisconnect, self.connectGeneration == generation,
                              !self.cableUnplugPause, Store.shared.settings.autoReconnect else { return }
                        self.performConnect(trigger: "占用后长冷却重连", silent: true)
                    }
                } else {
                    log("占用已重试 \(Self.maxBusyAttempts) 次仍被占用，先停下；插回线或点「立即连接」再继续")
                }
            } else if Store.shared.settings.autoReconnect && !userRequestedDisconnect {
                let earlyFail = Date().timeIntervalSince(attemptStartedAt) < 3.0
                scheduleReconnect(fast: earlyFail || !silent)
            }
            busyOutcome = false
            if !text.isEmpty && !silent {
                // 先记账，22 秒后还没连上才弹：期间若重试成功，用户就不必看到失败提示
                pendingManualAlert = text
                DispatchQueue.main.asyncAfter(deadline: .now() + 22) { [weak self] in
                    guard let self, let text = self.pendingManualAlert, !self.lastConnected else { return }
                    self.pendingManualAlert = nil
                    // 只有虚拟屏时没人能点 OK，模态框还会堵住主线程和全局快捷键，
                    // 结果就是 headless 下彻底卡死。没有可见屏就只记日志，交给自动重连（1.8.54）
                    guard self.hasVisibleScreenForPrompt() else {
                        log("连接失败提示跳过：当前只有虚拟屏，没有可见屏幕")
                        return
                    }
                    let alert = NSAlert()
                    alert.messageText = "未能连接 iPad"
                    alert.informativeText = text + "\n\n若系统设置里可以手动连上，请在设置窗「关于」分区点「导出诊断报告」后反馈，便于适配菜单文字。"
                    // runModal 会停住主线程；有屏时也给 10 秒自动关闭兜底，避免用户离开后永远停在这
                    let autoClose = Timer(timeInterval: 10, repeats: false) { _ in
                        NSApp.stopModal(withCode: .abort)
                    }
                    RunLoop.main.add(autoClose, forMode: .common)
                    let response = alert.runModal()
                    autoClose.invalidate()
                    if response == .abort { log("连接失败提示已超时关闭") }
                }
            }
        }
        startPendingManualConnectIfNeeded()
        refreshUI()
    }

    /// 手动连接撞上后台连接时，等旧连接收尾后立刻补发，避免用户点了没反应（1.7.18 修）
    private func startPendingManualConnectIfNeeded() {
        guard pendingManualConnect else { return }
        pendingManualConnect = false
        guard !userRequestedDisconnect else { return }
        log("手动连接：上一轮连接已收尾，立即发起")
        performConnect(trigger: "手动点击（排队）")
    }

    /// 只有 iPad 一块屏、且用户手动断开/拔 USB 时，先把黑幕铺上再断开：
    /// 别人若知道「断开→连接」两个快捷键，或直接拔线再插回，接回来看到的是锁定屏。
    private func autoLockBeforeDisconnectIfNeeded(logText: String, ipadWasPresent: Bool? = nil) {
        let settings = Store.shared.settings
        guard settings.autoLockOnDisconnect, !mask.isActive else { return }
        // 拔线瞬间系统可能已经把 iPad 屏摘掉，用 lastConnected 兜一下“刚才确实在用”
        let ipadPresent = ipadWasPresent ?? SystemProbe.hasIPadDisplay(matching: Store.shared.settings.ipadName)
        // 有真实外接屏时不锁：iPad 只是第二块屏，断开它不等于没屏可看
        guard !hasRealDisplay(), ipadPresent else { return }
        log(logText)
        mask.show()
        if settings.quickUnlockByShortcut {
            log("自动锁屏：免验证解锁开着，按「锁屏」快捷键可绕过这层锁")
        }
    }

    /// iPad 是唯一屏幕时断开前的确认：屏幕一黑就没有菜单可点，先问一句 1.8.39
    private func confirmDisconnectWithoutRealDisplay() -> Bool {
        let alert = NSAlert()
        alert.messageText = "iPad 是唯一屏幕，断开后画面会消失"
        alert.informativeText = "断开后只剩蓝牙键盘；要恢复按 ⌃⇧C（立即连接），或重开 PadLink。\n\n要离开一会儿，建议点「锁屏」，解锁后画面还在。"
        let dontAskBox = NSButton(checkboxWithTitle: "断连不再确认（之后可在设置里改回）", target: nil, action: nil)
        dontAskBox.state = .off
        dontAskBox.toolTip = "勾上后，iPad 单屏时断开前不再弹这个确认；想恢复提示可在设置「连接」里改回。"
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 22))
        dontAskBox.frame = accessory.bounds
        accessory.addSubview(dontAskBox)
        alert.accessoryView = accessory
        alert.addButton(withTitle: "仍然断开")
        alert.addButton(withTitle: "取消")
        let proceed = alert.runModal() == .alertFirstButtonReturn
        if proceed, dontAskBox.state == .on {
            Store.shared.mutate { $0.skipDisconnectConfirm = true }
            settingsWindow?.loadValues()
        }
        return proceed
    }

    private func performDisconnect() {
        // 本来就没连（也没在连）时，「断开随航」应当什么都不做：
        // 私有接口断开必然失败，旧兜底会去点控制中心的设备行，那是开关，点了反而连上（1.8.37 修）
        // 判据用带镜像兜底的强识别：镜像态 iPad 是 inactive 副屏、不在 NSScreen 列表里，
        // 只按名字查会漏掉，误以为没连而把断开快捷键忽略掉。
        let ipadPresent = SystemProbe.hasIPadDisplay(matching: Store.shared.settings.ipadName)
        if !isConnecting && !ipadPresent {
            log("断开随航：当前没有连接，忽略（避免把开关点成连接）")
            if statusItem != nil { refreshUI() }   // 命令行自检时菜单栏还没建，别碰它
            return
        }
        // iPad 是唯一屏幕时，断开＝把唯一画面关掉（默认不会自动锁屏，黑屏后连菜单都看不到）。
        // 所以先确认一次；已经锁屏着就不用问，反正本来就看不见内容。
        // 设置里勾了「不再弹确认提示」就直接断（1.8.40）
        if !hasRealDisplay(), !mask.isActive,
           !Store.shared.settings.skipDisconnectConfirm,
           !confirmDisconnectWithoutRealDisplay() { return }
        autoLockBeforeDisconnectIfNeeded(logText: "手动断开前自动锁屏（仅 iPad 单屏）")
        unplugCleanupGeneration += 1   // 手动断开：作废拔线回连清理，别让它又连一下
        connectGeneration += 1         // 作废已经发起/排队的自动连接
        pendingManualConnect = false
        userRequestedDisconnect = true
        resetSessionLayoutFlags()   // 手动断开：本次镜像/主屏布局一并作废，下次连接走扩展排列
        pendingManualAlert = nil     // 已经断开，别再弹「未能连接」（1.5.24 修）
        waitingSince = nil
        reconnectAttempts = 3        // 手动断开后不再自动重连
        wifiRetryAttempts = 3        // Wi-Fi 补连也停掉
        log("手动断开：本次运行内暂停所有自动连接，需手动点「立即连接」才恢复")
        let ipadName = activeIPadName ?? Store.shared.settings.ipadName
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            // 优先走底层：先通过随航接口释放会话引用，再结束显示代理，不弹菜单、不闪面板
            var ok = self.disconnectActive(fallbackName: ipadName)
            if !ok {
                ok = self.controller.disconnectByKillingAgent(confirmScreenGone: true)
            }
            if !ok {
                // 没有代理进程在跑（可能已经断开），再退回点菜单/控制中心
                ok = self.controller.disconnect(ipadName: ipadName)
            }
            DispatchQueue.main.async {
                if !ok {
                    log("断开失败：没有随航代理进程，菜单与控制中心也没点到 iPad")
                }
                self.refreshUI()
            }
        }
    }

    // MARK: 无显示器模式（虚拟显示器）

    /// 建虚拟屏：优先按 iPad 屏的真实尺寸 1:1 对齐，取不到再用设置里的默认值
    @discardableResult
    private func createVirtualDisplay() -> Bool {
        if hasRealDisplay() {
            log("已有真实显示器（HDMI/AirPlay/随航），不创建虚拟屏")
            return false
        }
        let settings = Store.shared.settings
        if let screen = DisplayUtil.sidecarScreen(), screen.frame.width > 0 {
            let scale = max(Int(screen.backingScaleFactor.rounded()), 1)
            log("按 iPad 实际尺寸建虚拟屏：\(Int(screen.frame.width))x\(Int(screen.frame.height)) @\(scale)x")
            return virtualDisplay.create(width: Int(screen.frame.width),
                                         height: Int(screen.frame.height),
                                         scale: scale)
        }
        return virtualDisplay.create(width: settings.virtualWidth,
                                     height: settings.virtualHeight,
                                     scale: 2)
    }

    private func enableHeadless() {
        if hasRealDisplay() {
            let alert = NSAlert()
            alert.messageText = "已经有真实显示器在用"
            alert.informativeText = "检测到 HDMI / AirPlay / 随航屏在线，此时不需要虚拟屏。\n为避免干扰真实显示的排布，无显示器模式已被跳过。"
            alert.runModal()
            log("拒绝了无显示器模式：已有真实显示器")
            return
        }
        guard createVirtualDisplay() else {
            let alert = NSAlert()
            alert.messageText = "虚拟显示器创建失败"
            alert.informativeText = "当前 macOS 可能已移除 CGVirtualDisplay 私有接口，无显示器模式暂时不可用。\n请保留一台实体显示器继续使用。"
            alert.runModal()
            return
        }
        Store.shared.mutate { $0.headlessMode = true }
        clearMirrorIfNeeded()
        log("无显示器模式已开启")
    }

    private func disableHeadless() {
        if let screen = DisplayUtil.sidecarScreen() {
            virtualDisplay.unmirror(display: DisplayUtil.displayID(of: screen))
        }
        virtualDisplay.destroy()
        Store.shared.mutate { $0.headlessMode = false }
        log("无显示器模式已关闭")
    }


    private func clearMirrorIfNeeded() {
        // 无头 MacBook 模式、以及手动快捷键切出来的强制镜像都由各自编排接管，别拆掉
        if Store.shared.settings.headlessMacBookMode || manualLayoutActive { return }
        // 没有真实屏时直接不参与：iPad 单独一块本来就是无头模式的正常单屏，不是被镜像。
        // 这时去 unmirror 会重写显示配置，把唯一的屏拆掉 —— 1.5.29 实测拔 HDMI 后闪断三次就出在这里。
        if !hasRealDisplay() {
            return
        }
        let ipadID: CGDirectDisplayID
        if let screen = DisplayUtil.sidecarScreen() {
            ipadID = DisplayUtil.displayID(of: screen)
        } else if let candidate = sidecarMirrorCandidateID() {
            // 镜像态副屏藏在 NSScreen 列表外：按在线 inactive 镜像关系兜底定位
            ipadID = candidate
        } else {
            return
        }
        guard ipadID != 0 else { return }
        // 镜像态下系统只报一块名叫 Sidecar Display 的屏，CGDisplayMirrorsDisplay 读不到主屏，
        // 所以这条判断不能只靠它——否则取消勾选后什么都不做（1.3.58 的 bug）
        let merged = NSScreen.screens.count == 1 && NSScreen.screens[0].localizedName.contains("Sidecar")
        let listedMirror = CGDisplayMirrorsDisplay(ipadID) != 0
        guard listedMirror || merged else { return }
        // 直接改显示配置，用「永久」写入系统布局——这样不依赖菜单栏结构，也不会被系统还原
        if virtualDisplay.unmirror(display: ipadID) {
            log("已把 iPad 切回扩展屏（已写入系统布局）")
            verifyUnmirrored(attempt: 0)
            return
        }
        // 兜底才用菜单
        let result = SidecarBridge.shared.selectRow(keywords: ["用作扩展显示器", "扩展显示器"], logPrefix: "还原")
        if result.matched != nil {
            log("已通过系统菜单把 iPad 切回扩展屏")
            verifyUnmirrored(attempt: 0)
        } else {
            log("切回扩展屏失败：显示配置与菜单都没成功")
        }
    }

    /// 是否处于「iPad 被并进镜像组」的状态（镜像态下系统只报一块 Sidecar 屏）
    private var isMergedMirror: Bool {
        guard let screen = DisplayUtil.sidecarScreen() else { return false }
        if CGDisplayMirrorsDisplay(DisplayUtil.displayID(of: screen)) != 0 { return true }
        let screens = NSScreen.screens
        return screens.count == 1 && screens[0].localizedName.contains("Sidecar")
    }

    /// 切回扩展屏后过几秒再看一眼，被系统按上次布局还原了就再补一次菜单操作
    private func verifyUnmirrored(attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            guard let self else { return }
            guard self.isMergedMirror else {
                log("扩展屏已确认生效")
                return
            }
            if attempt < 2 { self.retryUnmirrorViaMenu(attempt: attempt + 1) }
        }
    }

    private func retryUnmirrorViaMenu(attempt: Int) {
        guard attempt <= 2 else {
            log("切回扩展屏多次尝试仍未成功，可在系统设置 → 显示器 里手动点「用作扩展显示器」")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self else { return }
            guard self.isMergedMirror else { return }
            guard let screen = DisplayUtil.sidecarScreen() else { return }
            let id = DisplayUtil.displayID(of: screen)
            if id != 0, self.virtualDisplay.unmirror(display: id) {
                log("已把 iPad 切回扩展屏（第 \(attempt) 次，已写入系统布局）")
                self.verifyUnmirrored(attempt: attempt)
                return
            }
            let result = SidecarBridge.shared.selectRow(keywords: ["用作扩展显示器", "扩展显示器"], logPrefix: "还原")
            if result.matched != nil {
                log("已通过系统菜单把 iPad 切回扩展屏（第 \(attempt) 次）")
                self.verifyUnmirrored(attempt: attempt)
            } else {
                self.retryUnmirrorViaMenu(attempt: attempt + 1)
            }
        }
    }

    /// 设置变了：确保 iPad 还是第二块屏，不要被系统按上次布局还原成镜像
    private func reconcileMirror() {
        clearMirrorIfNeeded()
    }


    /// 设置变更后让虚拟屏状态与配置保持一致
    private func reconcileHeadless() {
        let settings = Store.shared.settings
        if settings.headlessMode && !virtualDisplay.isActive {
            createVirtualDisplay()
            clearMirrorIfNeeded()
        } else if !settings.headlessMode && virtualDisplay.isActive {
            if let screen = DisplayUtil.sidecarScreen() {
                virtualDisplay.unmirror(display: DisplayUtil.displayID(of: screen))
            }
            virtualDisplay.destroy()
        } else if settings.headlessMode {
            clearMirrorIfNeeded()
        }
    }

    /// 无头 MacBook 模式开关生效后，按当前连接状态补齐主屏/镜像；关闭时把镜像组拆开、iPad 退回副屏
    private func reconcileHeadlessMacBook() {
        guard hasIPadScreen() else { return }
        if Store.shared.settings.headlessMacBookMode {
            promoteIPadToMain("设置变更：无头 MacBook 模式")
        } else {
            // 手动快捷键（⌃⇧M）切出来的镜像布局归用户自己管，和 clearMirrorIfNeeded、
            // 拓扑遗留还原判定一样跳过，别被「关开关遗留清理」拆掉（设置变更广播会带起这条链路）。
            guard !manualLayoutActive else { return }
            // 只有确实存在强制布局遗留（会话标记 / 现场镜像关系 / 存底目标）才还原；
            // 普通扩展布局不在此重写，避免无关设置改动去动原本好用的排列。
            let hasLeftover = forcedLayoutActive || otherMirrorsIPad() || !forcedMirrorTargets.isEmpty
            if hasLeftover {
                revertForcedLayout(reason: "关闭无头 MacBook 模式")
            }
        }
    }

    /// 镜像态藏起来的随航副屏：在线但 inactive、镜像着另一块在线真实屏的非内置显示器。
    /// 镜像组里副屏不进 NSScreen 列表，只靠名字找会漏掉它，拆镜像时拆不到。
    private func sidecarMirrorCandidateID() -> CGDirectDisplayID? {
        let online = DisplayUtil.onlineDisplayIDs()
        let virtualID = virtualDisplay.displayID
        for id in online {
            guard id != virtualID, CGDisplayIsBuiltin(id) == 0, CGDisplayIsActive(id) == 0 else { continue }
            let mirrorOf = CGDisplayMirrorsDisplay(id)
            if mirrorOf != 0, online.contains(mirrorOf), mirrorOf != virtualID { return id }
        }
        return nil
    }

    /// 是否有其余显示器正镜像到 iPad（强制布局遗留的识别兜底；普通无头模式是虚拟屏镜像 iPad，不算）
    private func otherMirrorsIPad() -> Bool {
        guard let ipad = DisplayUtil.sidecarScreen() else { return false }
        let ipadID = DisplayUtil.displayID(of: ipad)
        let virtualID = virtualDisplay.displayID
        return DisplayUtil.onlineDisplayIDs().contains { id in
            guard id != 0, id != ipadID, id != virtualID else { return false }
            return CGDisplayMirrorsDisplay(id) == ipadID
        }
    }

    /// 拆掉强制布局：其余显示器取消镜像，iPad 退回副屏位置，不再占原点主屏
    private func revertForcedLayout(reason: String) {
        guard let ipad = DisplayUtil.sidecarScreen() else { return }
        let ipadID = DisplayUtil.displayID(of: ipad)
        let virtualID = virtualDisplay.displayID
        // 拆镜像、挪位置前先记下光标在 iPad 上的相对位置；布局稳定后系统可能把光标
        // 甩到主屏，到时把它拉回 iPad。光标原本不在 iPad 上就不干预。
        let mainH = CGDisplayBounds(CGMainDisplayID()).size.height
        let mouseAppKit = NSEvent.mouseLocation
        let mouseQuartz = CGPoint(x: mouseAppKit.x, y: mainH - mouseAppKit.y)
        let ipadBoundsBefore = CGDisplayBounds(ipadID)
        var cursorOnIpadBefore = false
        var relX: CGFloat = 0.5
        var relY: CGFloat = 0.5
        if NSMouseInRect(mouseQuartz, ipadBoundsBefore, false) {
            cursorOnIpadBefore = true
            let rawX = (mouseQuartz.x - ipadBoundsBefore.minX) / ipadBoundsBefore.width
            let rawY = (mouseQuartz.y - ipadBoundsBefore.minY) / ipadBoundsBefore.height
            relX = min(max(rawX, 0.15), 0.85)
            relY = min(max(rawY, 0.15), 0.85)
        }
        // 先逐个拆镜像：存底的目标屏 + 现场列表里的其余屏；镜像合并后现场枚举可能只剩主屏。
        var candidates = Set(forcedMirrorTargets)
        for screen in NSScreen.screens {
            let id = DisplayUtil.displayID(of: screen)
            if id != 0, id != ipadID, id != virtualID { candidates.insert(id) }
        }
        // 镜像副屏会变 inactive 并从 NSScreen.screens 消失，再按在线列表补一轮，否则拆不干净。
        for id in DisplayUtil.onlineDisplayIDs() {
            if id != 0, id != ipadID, id != virtualID { candidates.insert(id) }
        }
        var mirrorUnmirrorFailed = false
        for id in candidates {
            guard CGDisplayMirrorsDisplay(id) != 0 else { continue }
            let ok = virtualDisplay.unmirror(display: id)
            if ok {
                log("\(reason)：已取消显示器 \(id) 的镜像，恢复扩展")
            } else {
                // 不再无条件记成功：失败原因以 unmirror 层日志为准（屏已离开 / 在线真失败）
                if DisplayUtil.onlineDisplayIDs().contains(id) {
                    mirrorUnmirrorFailed = true
                    scheduleUnmirrorRetry(target: id, reason: reason, attempt: 1)
                }
                log("\(reason)：显示器 \(id) 镜像未拆成功，未确认恢复扩展")
            }
        }
        // 再把 iPad 从原点主屏挪到其余主屏旁边的副屏位置
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let cfg = config else {
            log("\(reason)：开启显示器配置失败，iPad 主屏位置未还原")
            return
        }
        var mainID: CGDirectDisplayID?
        if let main = NSScreen.screens.first(where: {
            let id = DisplayUtil.displayID(of: $0)
            return id != 0 && id != ipadID && id != virtualID
        }) {
            mainID = DisplayUtil.displayID(of: main)
        } else {
            mainID = DisplayUtil.onlineDisplayIDs().first { id in
                id != 0 && id != ipadID && id != virtualID
            }
        }
        if let mainID {
            let mainFrame = CGDisplayBounds(mainID)
            CGConfigureDisplayOrigin(cfg, ipadID, Int32(mainFrame.maxX + 20), Int32(mainFrame.minY))
        }
        if CGCompleteDisplayConfiguration(cfg, .permanently) == .success {
            forcedLayoutActive = false
            manualLayoutActive = false
            forcedMirrorTargets = []
            if mirrorUnmirrorFailed {
                log("\(reason)：iPad 位置已还原，但仍有显示器镜像未拆成功（见上方日志）")
            } else {
                log("\(reason)：已恢复扩展排列，iPad 为副屏")
            }
            // 布局稳定后把光标拉回 iPad；只在切换前光标就在 iPad 上时动手。
            guard cursorOnIpadBefore else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                guard let ipad = DisplayUtil.sidecarScreen() else { return }
                let id = DisplayUtil.displayID(of: ipad)
                let b = CGDisplayBounds(id)
                let pt = CGPoint(x: b.minX + relX * b.width, y: b.minY + relY * b.height)
                CGWarpMouseCursorPosition(pt)
                log("\(reason)：光标已留在 iPad 屏")
            }
        } else {
            CGCancelDisplayConfiguration(cfg)
            log("\(reason)：还原显示配置失败")
        }
    }

    /// 拆镜像在线失败后的延迟重试：隔 2.5 秒再试，最多两轮。
    /// 代次对不上、退出途中、握手/多切进行中、随航屏不在、目标离线、已有新的强制/手动布局、
    /// 或镜像已被别的路径拆开，都直接放弃；重试只调 unmirror，不触发任何 Wi‑Fi/USB 补连或连接状态变更。
    private func scheduleUnmirrorRetry(target: CGDirectDisplayID, reason: String, attempt: Int) {
        let generation = connectGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self else { return }
            guard !self.isTerminating, self.connectGeneration == generation else { return }
            guard !self.isConnecting, !self.multiSwitchInProgress else { return }
            guard !self.manualLayoutActive, !self.forcedLayoutActive else { return }
            guard DisplayUtil.sidecarScreen() != nil else { return }
            guard DisplayUtil.onlineDisplayIDs().contains(target) else { return }
            guard CGDisplayMirrorsDisplay(target) != 0 else { return } // 已被别的路径拆开
            let ok = self.virtualDisplay.unmirror(display: target)
            if ok {
                log("\(reason)：第 \(attempt) 次重试已取消显示器 \(target) 的镜像")
                return
            }
            if attempt < Self.maxUnmirrorRetryAttempts {
                self.scheduleUnmirrorRetry(target: target, reason: reason, attempt: attempt + 1)
            } else {
                log("\(reason)：显示器 \(target) 镜像多次重试仍未拆成功，可在系统设置 → 显示器 里手动改为扩展显示器")
            }
        }
    }

    // MARK: 菜单

    /// 菜单栏图标右下角小点的三种含义
    private enum IconState {
        case connected      // 绿：iPad 已连接
        case disconnected   // 灰：没连上
        case stalled        // 橙：iPad 插着、超过 30 秒仍没连上
    }

    /// 图标、菜单都缓存上一次的「长相」：每 3 秒重画一遍图标、重建一遍菜单是纯浪费
    private var lastIconStateName: String?
    private var lastMenuSignature: String?

    private func refreshUI() {
        let connected = lastConnected && !isConnecting
        var state: IconState = connected ? .connected : .disconnected

        // iPad 在 USB 上却没连上，超过 30 秒就把图标点成橙色，提示「插着但没连上」
        // 有外接屏时同样要提示：插线就是想把它当第二块屏，连不上得让人看见
        if !connected && lastIPadOnUSB {
            if waitingSince == nil { waitingSince = Date() }
            if let start = waitingSince, Date().timeIntervalSince(start) >= 30 {
                state = .stalled
            }
        } else if connected {
            waitingSince = nil
        }

        let stateName = "\(state)"
        if stateName != lastIconStateName {
            lastIconStateName = stateName
            statusItem.button?.image = menuBarIcon(state: state)
        }
        switch state {
        case .connected:
            statusItem.button?.toolTip = "PadLink \(kAppVersion) · iPad 已连接"
        case .stalled:
            statusItem.button?.toolTip = "PadLink \(kAppVersion) · iPad 插着但没连上，点菜单「立即连接」重试"
        case .disconnected:
            statusItem.button?.toolTip = isConnecting
                ? "PadLink \(kAppVersion) · 正在连接 iPad"
                : "PadLink \(kAppVersion) · 未连接 iPad"
        }
        refreshMenuIfNeeded()
    }

    /// 菜单内容只在状态、连接中、有没有真实屏、快捷键这几项变化时才重建
    private func refreshMenuIfNeeded() {
        let settings = Store.shared.settings
        let sig = "\(lastConnected)|\(isConnecting)|\(hasRealDisplay())|\(settings.shortcuts)|\(mask.isActive)|\(GlobalHotKeys.shared.failures.joined(separator: ","))|\(loginItemIssue()?.name ?? "")"
        guard sig != lastMenuSignature else { return }
        lastMenuSignature = sig
        menuNeedsUpdate(menu)
    }

    /// 菜单栏图标：优先使用 App 内置的 AppIcon.icns（18pt），缺失时退回系统 ipad 符号。
    /// 右下角的状态点：绿=已连接，灰=未连接，橙=iPad 插着但超过 30 秒没连上。
    private func menuBarIcon(state: IconState) -> NSImage? {
        let side: CGFloat = 18
        guard let path = Bundle.main.path(forResource: "AppIcon", ofType: "icns"),
              let base = NSImage(contentsOfFile: path) else {
            let fallback = NSImage(systemSymbolName: "ipad", accessibilityDescription: "PadLink 菜单栏图标")
            fallback?.isTemplate = true
            return fallback
        }
        let image = NSImage(size: NSSize(width: side, height: side))
        image.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        base.draw(in: NSRect(x: 0, y: 0, width: side, height: side),
                  from: NSRect(x: 0, y: 0, width: base.size.width, height: base.size.height),
                  operation: .sourceOver,
                  fraction: 1.0)
        let d: CGFloat = 4.5
        let dot = NSRect(x: side - d - 0.5, y: 0.5, width: d, height: d)
        let color: NSColor
        switch state {
        case .connected:
            color = NSColor(calibratedRed: 0.22, green: 0.78, blue: 0.35, alpha: 1.0)
        case .disconnected:
            color = NSColor(calibratedWhite: 0.62, alpha: 1.0)
        case .stalled:
            color = NSColor(calibratedRed: 0.98, green: 0.62, blue: 0.12, alpha: 1.0)
        }
        color.setFill()
        NSBezierPath(ovalIn: dot).fill()
        image.unlockFocus()
        image.isTemplate = false
        return image
    }

    /// 真正决定 PadLink 能不能干活的只有辅助功能（点菜单连 iPad）。
    private func permissionIssues() -> [(name: String, url: String)] {
        var list: [(name: String, url: String)] = []
        if !Privacy.accessiblityTrusted {
            list.append(("辅助功能", "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"))
        }
        return list
    }

    /// 开机自启没开只是少一个便利，不影响本次运行；单独给一条可点的提示。
    private func loginItemIssue() -> (name: String, url: String)? {
        let loginURL = "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"
        switch LoginItem.state {
        case .on: return nil
        case .off: return ("开机自启未开启（点一下开启）", loginURL)
        case .pending: return ("开机自启还没生效（点一下重开）", loginURL)
        case .disabled: return ("登录项还没放行（点一下去系统设置确认）", loginURL)
        }
    }

    /// 启动后 30 秒查一次，之后每 5 分钟一次；睡眠唤醒也查一次。状态变了才提醒，避免反复打扰。
    private func startPermissionAudit() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.auditPermissions(reason: "启动") }
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            self?.auditPermissions(reason: "定时")
        }
        NSWorkspace.shared.notificationCenter.addObserver(self,
                                                         selector: #selector(systemDidWake),
                                                         name: NSWorkspace.didWakeNotification,
                                                         object: nil)
    }

    @objc private func systemDidWake() { auditPermissions(reason: "唤醒") }

    private func auditPermissions(reason: String) {
        // 自检运行、首次引导还没看完时不插话，免得同一件事说两遍
        guard CommandLine.arguments.count <= 1, Store.shared.settings.didOnboard, !permissionAlertShowing else { return }
        // 「允许在后台」只有查 BTM 才知道，慢（约 8 秒），放后台查完再判断
        LoginItem.refreshBTM { [weak self] in self?.auditPermissionsNow(reason: reason) }
    }
    private func auditPermissionsNow(reason: String) {
        let issues = permissionIssues()
        let key = issues.map { $0.name }.joined(separator: "|")
        guard key != lastPermissionKey else { return }
        lastPermissionKey = key
        if issues.isEmpty {
            log("权限核验（\(reason)）：辅助功能已到位")
            return
        }
        log("权限核验（\(reason)）：缺少 \(issues.map { $0.name }.joined(separator: "、"))")
        showPermissionAlert(issues)
    }

    private func showPermissionAlert(_ issues: [(name: String, url: String)]) {
        guard !permissionAlertShowing else { return }
        permissionAlertShowing = true
        let alert = NSAlert()
        alert.messageText = "PadLink 缺权限，功能会失效"
        alert.informativeText = "缺：" + issues.map { $0.name }.joined(separator: "、")
            + "\n\n这几项决定它能不能自己起来、能不能连 iPad、锁屏后键盘能不能唤回画面。缺任何一项，软件就等于废了一半。"
            + (clearedInstallerQuarantine ? "\n\n安装包隔离属性已清理，请重新授权一次；之后重启不会再掉。" : "")
        alert.addButton(withTitle: "去处理")
        alert.addButton(withTitle: "稍后")
        if alert.runModal() == .alertFirstButtonReturn {
            handlePermissionFix(issues[0])
        }
        permissionAlertShowing = false
    }

    @objc private func menuFixPermissions() {
        guard let first = permissionIssues().first else { return }
        handlePermissionFix(first)
    }

    @objc private func menuFixLoginItem() {
        guard let login = loginItemIssue() else { return }
        handlePermissionFix(login)
    }

    /// 点告警后的动作：开机自启能自己修的就直接修并当场说明；只有系统那层没放行才把人送去设置
    private func handlePermissionFix(_ issue: (name: String, url: String)) {
        if issue.url.contains("LoginItems") {
            _ = LoginItem.set(true)
            LoginItem.refreshBTMSync()   // 同步读一次真实状态，别拿旧缓存下结论
            if LoginItem.state == .on { return }   // 已经开好了，不再弹窗打断人
            // 只有系统那层真没放行才需要人去点，先说清楚是哪儿再打开面板
            let stuck = NSAlert()
            stuck.messageText = "开机自启还没生效"
            stuck.informativeText = "到「系统设置 → 通用 → 登录项与扩展 → 打开时」，看看列表里有没有 PadLink：没有就点「+」把 /Applications/PadLink.app 加进去，有就留着别删。这一步只能手动，程序改不了。"
            stuck.addButton(withTitle: "打开设置")
            stuck.runModal()
            openLoginItemsPane()
            return
        }
        if let u = URL(string: issue.url) { NSWorkspace.shared.open(u) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        LoginItem.refreshBTM()   // 每 30 秒最多查一次，让「允许在后台」被关能立刻反映到菜单
        menu.removeAllItems()

        // 权限缺失排在最前：这些不是体验问题，缺了就等于软件废了
        let issues = permissionIssues()
        if !issues.isEmpty {
            let warn = NSMenuItem(title: "⚠︎ 缺权限：" + issues.map { $0.name }.joined(separator: "、"),
                                  action: #selector(menuFixPermissions), keyEquivalent: "")
            warn.target = self
            warn.toolTip = "缺这两项会直接影响连接或锁屏后唤回键盘；点一下去对应设置打开"
            menu.addItem(warn)
        }
        // 快捷键被别的 App 占用时，菜单里直接给一条可点的提示，不只在日志里说（1.7.19）
        if !GlobalHotKeys.shared.failures.isEmpty {
            let warn = NSMenuItem(title: "⚠︎ 快捷键没注册上：" + GlobalHotKeys.shared.failures.joined(separator: "、"),
                                  action: #selector(menuOpenSettings), keyEquivalent: "")
            warn.target = self
            warn.toolTip = "多半是组合键被别的 App 占着；PadLink 每 30 秒自己重试，释放后会自动恢复；不想等可点这里换一个"
            menu.addItem(warn)
        }
        if let login = loginItemIssue() {
            let item = NSMenuItem(title: login.name, action: #selector(menuFixLoginItem), keyEquivalent: "")
            item.target = self
            item.toolTip = "开机自启是可选便利项，不影响本次运行；点一下尝试开启"
            menu.addItem(item)
        }

        /// 按设置里的（或默认的）快捷键给菜单项挂上组合键
        func applyShortcut(_ item: NSMenuItem, _ action: ShortcutAction) {
            guard let shortcut = effectiveShortcut(action) else {
                item.keyEquivalent = ""
                return
            }
            item.keyEquivalent = shortcut.key
            item.keyEquivalentModifierMask = shortcut.modifiers
        }

        // 顶部直接给动作，不再挂 USB / 网络这些技术状态（它们只进日志和诊断报告）
        // 「断开随航」不放在这里：它和「锁屏」是一对离开动作，挪到锁屏下面固定摆着（1.8.39）。
        // 连上之后就不该再出现「立即连接」；连接进行中给一条不可点的进度提示。
        let realScreen = hasRealDisplay()
        if isConnecting {
            let connecting = NSMenuItem(title: "正在连接 iPad…", action: nil, keyEquivalent: "")
            connecting.isEnabled = false
            menu.addItem(connecting)
        } else if !lastConnected {
            let connect = NSMenuItem(title: "立即连接", action: #selector(menuConnect), keyEquivalent: "")
            connect.target = self
            applyShortcut(connect, .connect)
            menu.addItem(connect)
        }

        if !menu.items.isEmpty { menu.addItem(.separator()) }

        let maskItem = NSMenuItem(title: mask.isActive ? "解锁" : "锁屏",
                                  action: #selector(menuToggleMask), keyEquivalent: "")
        maskItem.target = self
        applyShortcut(maskItem, .mask)
        menu.addItem(maskItem)

        // 断开随航紧跟锁屏，位置固定；但没连上时不出现——没东西可断，
        // 留一个灰项只会让菜单显得多。连接中/已连接才显示（1.8.48）。
        if lastConnected || isConnecting {
            let disconnectItem = NSMenuItem(title: "断开随航", action: #selector(menuDisconnect), keyEquivalent: "")
            disconnectItem.target = self
            disconnectItem.isEnabled = true
            disconnectItem.toolTip = realScreen
                ? "断开后本次运行内不再自动连接；要恢复点「立即连接」，或重新打开 PadLink"
                : "iPad 是唯一屏幕：断开后画面会消失，会先弹一次确认"
            applyShortcut(disconnectItem, .disconnect)
            menu.addItem(disconnectItem)
        }

        // 主副屏切换：iPad 副屏 ↔ 主屏/镜像 互换。
        // 只有 iPad 一块屏（或已在强制镜像、存底目标也为空）时整个入口不出现，而不是灰着占位置；
        // 无头 MacBook 模式由固定开关接管主屏/镜像，这里不提供手动切换入口。
        if (lastConnected || isConnecting) && !Store.shared.settings.headlessMacBookMode {
            let ipadID = DisplayUtil.sidecarScreen().map { DisplayUtil.displayID(of: $0) } ?? 0
            let otherCount = DisplayUtil.onlineDisplayIDs().filter { id in
                return id != 0 && id != ipadID && id != virtualDisplay.displayID
            }.count
            let canToggle = otherCount > 0 || !forcedMirrorTargets.isEmpty
            if canToggle {
                let toggleItem = NSMenuItem(title: "主副屏切换", action: #selector(menuToggleMain), keyEquivalent: "")
                toggleItem.target = self
                toggleItem.isEnabled = true
                toggleItem.toolTip = "iPad 当主屏、其余显示器镜像 iPad；再按一次退回扩展排列"
                applyShortcut(toggleItem, .toggleMain)
                menu.addItem(toggleItem)
            }
        }

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "设置", action: #selector(menuOpenSettings), keyEquivalent: "")
        settingsItem.target = self
        applyShortcut(settingsItem, .settings)
        menu.addItem(settingsItem)

        // 多 iPad 是可选模块：未启用时菜单不出现，避免单 iPad 用户被无关项打扰；
        // 启用后保留菜单入口，切换设备时不用每次翻设置。
        if multiIPadController.isEnabled {
            let multiItem = NSMenuItem(title: "多 iPad 管理…", action: #selector(menuOpenMultiIPad), keyEquivalent: "")
            multiItem.target = self
            menu.addItem(multiItem)
        }

        let helpItem = NSMenuItem(title: "使用说明", action: #selector(menuOpenHelp), keyEquivalent: "")
        helpItem.target = self
        menu.addItem(helpItem)

        // 打赏入口独立成组，落在「退出」之前：找退出时视线会扫到这里，
        // 但上下都有分隔线，不会误点；也不做首次启动弹窗，只有主动点才出现。
        menu.addItem(.separator())

        let donateItem = NSMenuItem(title: "支持开发", action: #selector(menuOpenDonate), keyEquivalent: "")
        donateItem.target = self
        menu.addItem(donateItem)

        menu.addItem(.separator())

        // 连接状态已由「断开随航 / 立即连接」体现，版本号在设置窗口底部可查，这里都不再占位
        let quit = NSMenuItem(title: "退出 PadLink", action: #selector(menuQuit), keyEquivalent: "")
        quit.target = self
        applyShortcut(quit, .quit)
        menu.addItem(quit)
    }

    private func appVersionText() -> String { padLinkVersionText() }

    // MARK: 菜单动作

    /// 全局快捷键按下后走这里：动作和菜单里点的是同一套
    func performShortcutAction(_ action: ShortcutAction) {
        // 锁屏遮罩盖住了菜单栏：退出绝对不行——遮罩是我们自己盖的一层，
        // 程序一退黑幕就跟着消失，等于不用密码回桌面。
        // 断开随航不再拦：用户明确要求锁屏时也能主动断；断开后仍可按「立即连接」恢复。
        if mask.isActive && action == .quit {
            log("锁屏中，忽略「\(action.title)」快捷键")
            return
        }
        if mask.isActive && action == .disconnect {
            log("锁屏中，允许断开随航（可用「立即连接」恢复）")
        }
        switch action {
        case .connect: menuConnect()
        case .disconnect: menuDisconnect()
        case .mask: menuToggleMask()
        case .settings: menuOpenSettings()
        case .quit: menuQuit()
        case .toggleMain: toggleMainSecondary()
        }
    }

    /// 把设置里的组合键注册成系统级热键（菜单项上的 keyEquivalent 只在菜单展开时管用）
    func syncGlobalHotKeys() {
        GlobalHotKeys.shared.sync(target: self)
    }

    /// 主副屏互换：iPad 在副屏 → 挪成主屏、其余显示器镜像 iPad；iPad 已是主屏 → 拆镜像、退回副屏。
    /// 只有一块 iPad 屏时按了不生效；这是手动临时切换，不写入任何固定开关状态。
    @objc private func toggleMainSecondary() {
        guard let ipad = DisplayUtil.sidecarScreen() else {
            log("主副屏切换：iPad 屏不在位，忽略")
            return
        }
        // 无头 MacBook 模式开启时主屏/镜像由开关接管，手动切换一律忽略，避免把强制布局拆掉再被推回造成闪屏
        if Store.shared.settings.headlessMacBookMode {
            log("主副屏切换：无头 MacBook 模式开启，忽略")
            return
        }
        let ipadID = DisplayUtil.displayID(of: ipad)
        let virtualID = virtualDisplay.displayID
        let others = DisplayUtil.onlineDisplayIDs().filter { id in
            return id != 0 && id != ipadID && id != virtualID
        }
        // 镜像合并后现场枚举可能只剩 iPad；存底的镜像目标屏也算「另一块屏」
        guard !others.isEmpty || !forcedMirrorTargets.isEmpty else {
            log("主副屏切换：没有另一块显示器，忽略")
            return
        }
        let bounds = CGDisplayBounds(ipadID)
        let ipadMain = bounds.origin.x == 0 && bounds.origin.y == 0
        log("主副屏切换：iPad id=\(ipadID) 其余屏=\(others) 存底=\(forcedMirrorTargets) ipadMain=\(ipadMain)")
        if ipadMain {
            revertForcedLayout(reason: "快捷键：主副屏切换")
        } else {
            promoteIPadToMain("快捷键：主副屏切换", forced: true, userInitiated: true)
        }
    }

    @objc private func menuToggleMain() { toggleMainSecondary() }

    @objc private func menuConnect() {
        // 手动点「立即连接」就是「我现在要连」：把自动连接的两道暂停一起解除，
        // 否则这次连上了、下次掉线却不补连（1.5.24 修）
        unplugCleanupGeneration += 1   // 手动连接：作废拔线回连清理，别把这次新连接断掉
        cableUnplugPause = false
        userRequestedDisconnect = false
        pendingManualAlert = nil
        if isConnecting {
            // 已有一轮连接在跑：不递增连接代次、不打断当前这轮设备列表轮询，
            // 避免反复按快捷键把半秒一问的等待计时反复清零；等它收尾后按排队补发。
            pendingManualConnect = true
            log("手动连接：已有连接正在进行，排队等它收尾（不打断当前轮询）")
            return
        }
        connectGeneration += 1         // 手动连接是新的连接意图，旧连接应立即让路
        pendingManualConnect = false
        performConnect(trigger: "手动点击")
    }

    @objc private func menuDisconnect() {
        performDisconnect()
    }




    @objc private func menuToggleMask() {
        // 遮罩是自绘的一层黑幕，撤掉它必须过系统验证；以前这里直接 hide()，
        // 结果「锁屏」快捷键按两下就回到桌面、不用密码（1.5.39 修）
        if mask.isActive {
            // 「锁屏快捷键免验证」勾上时才直接开，默认仍走系统验证
            if Store.shared.settings.quickUnlockByShortcut { mask.quickUnlock() } else { mask.requestUnlock() }
        } else {
            mask.show()
        }
        refreshUI()
    }


    @objc private func menuOpenSettings() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(onExportDiagnostics: { [weak self] in
                self?.menuExportDiagnostics()
            }, onShowOnboarding: { [weak self] in
                self?.showFirstRunOnboarding()
            })
            settingsWindow?.onSettingsSaved = { [weak self] name in
                self?.activeIPadName = name
                self?.activeIPadID = nil
            }
            settingsWindow?.onOpenMultiIPad = { [weak self] in
                self?.menuOpenMultiIPad()
            }
            settingsWindow?.onOpenHelp = { [weak self] in
                self?.menuOpenHelp()
            }
            settingsWindow?.onMultiIPadEnabledChanged = { [weak self] enabled in
                guard let self else { return }
                self.multiIPadController.setEnabled(enabled)
                self.ensureActiveIPadIdentity()
                if let window = self.multiIPadWindow {
                    let rows = self.multiIPadController.refreshKnown()
                    window.reload(rows: rows,
                                  activeID: self.hasIPadScreen() ? self.activeIPadID : nil,
                                  preferredID: Store.shared.settings.multiIPad?.preferredIPadID,
                                  enabled: enabled)
                }
                self.refreshUI()
            }
        }
        if let w = settingsWindow?.window { centerOnMouseScreen(w) }
        settingsWindow?.showWindow(nil)
        settingsWindow?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }


    @objc private func menuOpenMultiIPad() {
        if multiIPadWindow == nil {
            let window = MultiIPadWindowController()
            window.onRefresh = { [weak self] in
                guard let self else { return [] }
                self.ensureActiveIPadIdentity()
                let rows = self.multiIPadController.refreshKnown()
                window.reload(rows: rows, activeID: self.hasIPadScreen() ? self.activeIPadID : nil,
                              preferredID: Store.shared.settings.multiIPad?.preferredIPadID,
                              enabled: self.multiIPadController.isEnabled)
                return rows
            }
            window.onPreferred = { [weak self] device in
                self?.multiIPadController.setPreferred(device)
                self?.refreshUI()
            }
            window.onConnect = { [weak self] device in
                self?.connectMultiIPad(device)
            }
            multiIPadWindow = window
        }
        let rows = multiIPadController.refreshKnown()
        ensureActiveIPadIdentity()
        multiIPadWindow?.reload(rows: rows,
                                activeID: hasIPadScreen() ? activeIPadID : nil,
                                preferredID: Store.shared.settings.multiIPad?.preferredIPadID,
                                enabled: multiIPadController.isEnabled)
        if let w = multiIPadWindow?.window { centerOnMouseScreen(w) }
        multiIPadWindow?.showWindow(nil)
        multiIPadWindow?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 显式连接某台：没屏直接连；已连别的先断开再连。
    private func connectMultiIPad(_ device: IPadDevice) {
        guard multiIPadController.isEnabled else {
            log("多 iPad：还没启用，忽略连接「\(device.name)」")
            return
        }
        if hasIPadScreen() {
            ensureActiveIPadIdentity()
            // 只按系统 ID 认“已经在用”。两台同名 iPad 的名字一样，
            // 不能再靠名字判断，否则点第二台会被第一台挡住。
            if activeIPadID == device.id {
                log("多 iPad：\(device.name) 已经在用，不重复连接")
                reloadMultiIPadWindow()
                return
            }
            // 默认单 iPad 路径以前不写 ID；屏在位、接口只有这一台，就按“正在用”处理。
            let live = multiIPadController.liveDevices()
            if activeIPadID == nil,
               live.count == 1,
               live[0].id == device.id {
                activeIPadID = device.id
                activeIPadName = device.name
                log("多 iPad：接口只有「\(device.name)」且屏在位，按已连接处理")
                reloadMultiIPadWindow()
                return
            }
            switchMultiIPad(device)
        } else {
            userRequestedDisconnect = false
            activeIPadID = device.id
            activeIPadName = device.name
            log("多 iPad：手动连接「\(device.name)」")
            performConnect(trigger: "多 iPad 手动连接", silent: false, targetID: device.id)
        }
    }

    /// 切换：先让旧屏消失，再连目标；全程不碰 userRequestedDisconnect，避免把新连接也挡住。
    private func switchMultiIPad(_ device: IPadDevice) {
        log("多 iPad：切换到「\(device.name)」")
        connectGeneration += 1
        let generation = connectGeneration
        multiSwitchInProgress = true
        userRequestedDisconnect = false
        pendingManualConnect = false
        reconnectAttempts = 3
        wifiRetryAttempts = 3
        let oldID = activeIPadID
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            var ok = false
            if let oldID {
                ok = self.controller.apiDisconnect(deviceID: oldID)
            }
            if !ok {
                ok = self.controller.disconnectByKillingAgent(confirmScreenGone: true)
            }
            // 等旧屏真的消失；没消失就不硬切，避免两个会话打架。
            for _ in 0..<20 {
                if !self.hasIPadScreen() { break }
                Thread.sleep(forTimeInterval: 0.5)
            }
            // 上一轮连接可能还在收尾；等它把 isConnecting 放掉再连目标。
            for _ in 0..<20 where self.isConnecting {
                Thread.sleep(forTimeInterval: 0.5)
            }
            DispatchQueue.main.async {
                // 从这里开始允许自动重连；performConnect 自己会置 isConnecting，
                // 切换前的掉线轮询已经被 multiSwitchInProgress 挡住。
                self.multiSwitchInProgress = false
                guard self.connectGeneration == generation, !self.userRequestedDisconnect else { return }
                guard !self.hasIPadScreen() else {
                    log("多 iPad：旧屏没有消失，取消切换到「\(device.name)」")
                    self.refreshUI()
                    return
                }
                self.activeIPadID = device.id
                self.activeIPadName = device.name
                self.performConnect(trigger: "多 iPad 切换", silent: false, targetID: device.id)
                self.refreshUI()
            }
        }
    }

    @objc private func menuExportDiagnostics() {
        if let url = Diagnostics.export(controller: controller) {
            NSWorkspace.shared.selectFile(url.path, inFileViewerRootedAtPath: Log.shared.dir.path)
        } else {
            let alert = NSAlert()
            alert.messageText = "诊断报告导出失败"
            alert.informativeText = "请检查 \(Log.shared.dir.path) 是否可写。"
            alert.runModal()
        }
    }

    /// 首次启动的说明框：解释为什么需要辅助功能、顺手问一句要不要开机自启。
    /// 只弹一次，之后由用户自己在设置里点「检查辅助功能权限」补授权。
    /// 首次启动的三步向导（插线 / 授权辅助功能 / 开机自启），三项都成就自动关掉
    private var onboardingWindow: FirstRunWindowController?

    private func showFirstRunOnboarding() {
        if onboardingWindow == nil {
            onboardingWindow = FirstRunWindowController { [weak self] in
                Store.shared.mutate { $0.didOnboard = true }
                self?.onboardingWindow?.close()
                self?.onboardingWindow = nil
            }
        }
        onboardingWindow?.onClose = { [weak self] in
            self?.onboardingWindow = nil
            self?.offerInstallerCleanupIfNeeded()
        }
        onboardingWindow?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func menuQuit() {
        // 无头模式下 iPad 是唯一可见屏，直接退会把画面当场弄黑（帮助里也这么提醒过）。
        // 这里弹一个跟「设置」同样式的确认窗：可锁屏、可坚持退出，也可以点窗口外／按 Esc 直接作罢。
        // 早先用的是系统 NSAlert，只有「锁屏 / 仍要退出」两条路，想反悔无路可走（1.5.39 换掉）。
        // 安装脚本用 osascript 发 quit 事件，走的是 terminate 而不是这个动作，不会被这里拦住。
        if !hasRealDisplay() {
            guard quitConfirm == nil else { return }
            let panel = QuitConfirmController(
                onLock: { [weak self] in self?.menuToggleMask() },
                onQuit: { [weak self] in
                    self?.quitFromMenu = true
                    NSApp.terminate(nil)
                },
                onClose: { [weak self] in self?.quitConfirm = nil }
            )
            quitConfirm = panel
            panel.present()
            return
        }
        quitFromMenu = true
        NSApp.terminate(nil)
    }

    @objc private func menuOpenDonate() {
        if donateWindow == nil { donateWindow = DonateWindowController() }
        if let w = donateWindow?.window { centerOnMouseScreen(w) }
        donateWindow?.showWindow(nil)
        donateWindow?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func menuOpenHelp() {
        if helpWindow == nil { helpWindow = HelpWindowController() }
        if let w = helpWindow?.window { centerOnMouseScreen(w) }
        helpWindow?.showWindow(nil)
        helpWindow?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }


    private func applyHotCorner() {
        let settings = Store.shared.settings
        hotCorner.update(corner: settings.hotCorner, enabled: settings.hotCornerEnabled) { [weak self] in
            guard let self else { return }
            if !self.mask.isActive { self.mask.show() }
        }
    }
}

// MARK: - 桥接（供设置窗口访问主控制器能力）

final class SidecarBridge {
    static let shared = SidecarController()
}

// MARK: - 启动

/// 单实例锁的文件描述符；进程退出时由系统关闭，文件本身留在 Application Support。
private var singleInstanceLockFD: Int32 = -1

/// 原子单实例锁：先 flock，再查 LaunchServices。两个进程同时启动时只有一个能拿到锁，
/// 不会再出现“双方都在对方登记前查一遍、都通过”的竞态。
private func acquireSingleInstanceLock() -> Bool {
    let dir = NSHomeDirectory() + "/Library/Application Support/PadLink"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let path = dir + "/PadLink.lock"
    let fd = open(path, O_CREAT | O_RDWR, 0o600)
    guard fd >= 0 else {
        // 锁文件建不出来时不要让 App 起不来，退回原来的 runningApplications 检查。
        return true
    }
    if flock(fd, LOCK_EX | LOCK_NB) == 0 {
        singleInstanceLockFD = fd
        return true
    }
    close(fd)
    return false
}

func runApp() {
    // 单实例保护：先用原子文件锁挡住同时启动，再用 LaunchServices 查已经登记的旧实例。
    // 开机时「登录项」和「LaunchAgent」可能各拉起一份，第二份会跟第一份抢虚拟屏和随航会话。
    if CommandLine.arguments.count == 1 {
        guard acquireSingleInstanceLock() else {
            FileHandle.standardOutput.write("已有一份 PadLink 在运行，这份退出\n".data(using: .utf8)!)
            exit(0)
        }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: "com.wsj.padlink")
            .filter {
                // 进程已经退出、只是 LaunchServices 还留着登记时，不能算“在运行”，
                // 否则被杀过一次之后就再也起不来
                $0.processIdentifier != getpid() && !$0.isTerminated && kill($0.processIdentifier, 0) == 0
            }
        if let other = others.first {
            FileHandle.standardOutput.write("已有一份 PadLink 在运行（PID \(other.processIdentifier)），这份退出\n".data(using: .utf8)!)
            exit(0)
        }
    }

    // 一次性调试开关（会动屏幕布局、模拟点击等）默认拦掉，必须再加 --dev 才执行
    if !CommandLine.arguments.contains("--dev") {
        let normal: Set<String> = ["--probe", "--apidevices", "--apidisconnect", "--apiconnect", "--apicfg", "--windump", "--menudump", "--settingsshot", "--helpshot", "--windowpos", "--alertmute", "--nettest"]
        for arg in CommandLine.arguments.dropFirst() where arg.hasPrefix("--") {
            if !normal.contains(arg) {
                print("「\(arg)」是开发调试开关，要在前面加 --dev 才会执行。")
                exit(2)
            }
        }
    }

    // 命令行自检（--probe / --menudump / --diag 等）：命中就打印结果自己退出
    handleCommandLineSelfChecks()

    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}

// MARK: - 首次启动向导

/// 三步引导：① 开机自启（首启自动登记）→ ② 授权辅助功能 → ③ 插线 / 无线连接；三项都绿自动关窗
final class FirstRunWindowController: NSWindowController, NSWindowDelegate {

    private let doneHandler: () -> Void
    private var refreshTimer: Timer?
    private var finished = false
    /// 上一轮轮询时辅助功能是否已授权；只在「未授权 → 已授权」跳变时把窗拉回前台。
    private var wasTrusted = Privacy.accessiblityTrusted
    /// 仅开发截图用：非 nil 时按这组固定状态渲染，不走实时探测；真实首启流程保持 nil。
    var mockState: (trusted: Bool, connected: Bool, plugged: Bool, login: LoginItem.State)?

    private let dots = (1...3).map { _ in FirstRunWindowController.makeDot() }
    private let step1Title = NSTextField(labelWithString: "③ 插线，或无线点「立即连接」")
    private let step1Hint = NSTextField(wrappingLabelWithString: "数据线直插 Mac 会自动握手；无线时两端都开 Wi-Fi 和蓝牙，在软件里点「立即连接」。随航连上、iPad 成为显示器后这一条变绿。")
    /// 只在“检测到唯一一台 iPad，且名称不一致”时出现；同名/没设备时不占地方。
    private let nameHint = NSTextField(wrappingLabelWithString: "")
    private let nameNoteRow = NSStackView()
    private let step2Title = NSTextField(labelWithString: "② 授权「辅助功能」")
    private let step2Hint = NSTextField(wrappingLabelWithString: "PadLink 要替你去点系统菜单栏的「显示器」图标，才能通过随航连上 iPad。缺了这项，连不上。授权会跳到系统设置，勾上 PadLink 再回来。")
    private let loginTitle = NSTextField(labelWithString: "① 开机自启：已自动生效")
    private let loginHint = NSTextField(wrappingLabelWithString: "已在启动时自动登记到系统「登录项 → 打开时」；之后想关，到「设置」里关掉即可。")
    private let axButton = NSButton(title: "打开系统设置", target: nil, action: nil)
    private let loginButton = NSButton(title: "开启", target: nil, action: nil)

    init(onAllDone: @escaping () -> Void) {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 440, height: 400),
                            styleMask: [.titled, .closable],
                            backing: .buffered,
                            defer: false)
        panel.title = "PadLink 第一次使用"
        centerOnMouseScreen(panel)
        panel.isReleasedWhenClosed = false
        doneHandler = onAllDone
        super.init(window: panel)
        panel.delegate = self
        buildUI()
        refresh()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    required init?(coder: NSCoder) { fatalError("不支持从 nib 加载") }

    private static func makeDot() -> NSTextField {
        let dot = NSTextField(labelWithString: "●")
        dot.font = NSFont.systemFont(ofSize: 13, weight: .bold)
        dot.textColor = .tertiaryLabelColor
        return dot
    }

    private func buildUI() {
        guard let window = window, let content = window.contentView else { return }
        for title in [step1Title, step2Title, loginTitle] {
            title.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        }
        for hint in [step1Hint, nameHint, step2Hint, loginHint] {
            hint.preferredMaxLayoutWidth = 360
            hint.font = NSFont.systemFont(ofSize: 11)
            hint.textColor = .secondaryLabelColor
            hint.maximumNumberOfLines = 0
            hint.lineBreakMode = .byWordWrapping
        }

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 24, bottom: 22, right: 24)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let title = NSTextField(labelWithString: "三件事确认好就能用")
        title.font = NSFont.systemFont(ofSize: 16, weight: .semibold)
        stack.addArrangedSubview(title)

        let subtitle = NSTextField(wrappingLabelWithString: "PadLink 让 iPad 当 Mac 的第二块屏：插着线自动连，同一 Wi-Fi 也能发现；拔线自动断，开机自己起。第一次使用要确认三件事：开机自启、辅助功能、iPad 连上。开机自启首启已自动登记，之后可在「设置」里关闭；辅助功能需要跳到系统设置授权。")
        subtitle.preferredMaxLayoutWidth = 392
        subtitle.font = NSFont.systemFont(ofSize: 11)
        subtitle.textColor = .secondaryLabelColor
        subtitle.maximumNumberOfLines = 0
        subtitle.lineBreakMode = .byWordWrapping
        stack.addArrangedSubview(subtitle)

        func makeRow(dot: NSTextField, title: NSTextField, hint: NSTextField, button: NSButton?) -> NSStackView {
            let texts = NSStackView(views: [title, hint])
            texts.orientation = .vertical
            texts.alignment = .leading
            texts.spacing = 3
            var views: [NSView] = [dot, texts]
            if let button { views.append(button) }
            let row = NSStackView(views: views)
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 10
            dot.widthAnchor.constraint(equalToConstant: 14).isActive = true
            texts.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return row
        }

        axButton.target = self
        axButton.action = #selector(openAX)
        loginButton.target = self
        loginButton.action = #selector(enableLogin)

        // 顺序：① 开机自启 → ② 授权辅助功能 → ③ 插线 / 无线连接
        stack.addArrangedSubview(makeRow(dot: dots[0], title: loginTitle, hint: loginHint, button: loginButton))
        stack.addArrangedSubview(makeRow(dot: dots[1], title: step2Title, hint: step2Hint, button: axButton))

        let step1Row = makeRow(dot: dots[2], title: step1Title, hint: step1Hint, button: nil)
        stack.addArrangedSubview(step1Row)
        stack.setCustomSpacing(4, after: step1Row)

        // 名字不单独做固定提示：只有检测到唯一一台 iPad 且名字不一致时才显示。
        nameNoteRow.orientation = .horizontal
        nameNoteRow.alignment = .top
        nameNoteRow.spacing = 10
        let nameNoteSpacer = NSView()
        nameNoteSpacer.widthAnchor.constraint(equalToConstant: 14).isActive = true
        nameNoteRow.addArrangedSubview(nameNoteSpacer)
        nameNoteRow.addArrangedSubview(nameHint)
        nameNoteRow.isHidden = true
        stack.addArrangedSubview(nameNoteRow)

        let footer = NSTextField(wrappingLabelWithString: "三项都绿了，这个窗口会自动消失。开机自启首启已自动登记，之后可在「设置」里关闭；辅助功能缺了连不上 iPad。以后想再看细节，点菜单栏里的「使用说明」。")
        footer.preferredMaxLayoutWidth = 392
        footer.font = NSFont.systemFont(ofSize: 11)
        footer.textColor = .secondaryLabelColor
        footer.maximumNumberOfLines = 0
        footer.lineBreakMode = .byWordWrapping
        stack.addArrangedSubview(footer)

        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor),
            stack.widthAnchor.constraint(equalToConstant: 440),
        ])
        window.setContentSize(stack.fittingSize)
    }

    @objc private func openAX() { openAccessibilityPane() }

    @objc private func enableLogin() {
        if let failure = LoginItem.set(true) { log("登录项设置失败：\(failure)") }
        // 光有 plist 不算数，还要系统「登录项」里放行；顺手把面板打开让人确认
        if LoginItem.state != .on { openLoginItemsPane() }
        refresh()
    }

    func refresh() {
        LoginItem.refreshBTM()   // 30 秒节流，用来及时发现「允许在后台」被关
        let settings = Store.shared.settings
        let plugged = mockState?.plugged
            ?? (SystemProbe.hasIPadOnUSB(matching: settings.ipadName,
                                        sidecarNames: SidecarBridge.shared.apiDeviceNames())
                || SystemProbe.hasIPadDisplay(matching: settings.ipadName))
        let connected = mockState?.connected
            ?? SystemProbe.hasIPadDisplay(matching: settings.ipadName)
        let trusted = mockState?.trusted ?? Privacy.accessiblityTrusted
        let loginState = mockState?.login ?? LoginItem.state

        // 辅助功能刚从「未授权」变成「已授权」：把被系统设置遮住的引导窗拉回前台
        if trusted && !wasTrusted {
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
        wasTrusted = trusted

        // 名称提示只在真的不一致时出现；同名或没设备时不打扰。截图 mock 态不显示名称提示。
        let currentName = settings.ipadName.trimmingCharacters(in: .whitespacesAndNewlines)
        if mockState == nil, let actualName = SidecarBridge.shared.soleDeviceName(),
           !DeviceName.matches(actualName, currentName) {
            nameHint.stringValue = "检测到这台 iPad 叫「\(actualName)」，当前填的是「\(currentName.isEmpty ? "空" : currentName)」。到设置页点「同步」即可；不改也能用。"
            nameNoteRow.isHidden = false
        } else {
            nameHint.stringValue = ""
            nameNoteRow.isHidden = true
        }

        step1Title.stringValue = connected ? "③ 已经连上了" : (plugged ? "③ iPad 已插好，正在连…" : "③ 插线，或无线点「立即连接」")
        step1Hint.stringValue = connected
            ? "已经连上了；继续完成上面的开机自启和辅助功能。"
            : (plugged ? "检测到 iPad 了，系统正在握手，几秒钟就好。" : "数据线直插 Mac 会自动握手；无线时两端都开 Wi-Fi 和蓝牙，在软件里点「立即连接」。随航连上、iPad 成为显示器后这一条变绿。")
        dots[2].textColor = plugged ? .systemGreen : .tertiaryLabelColor

        dots[1].textColor = trusted ? .systemGreen : .tertiaryLabelColor
        axButton.isHidden = trusted

        // 标题只放一句短话，细节落到下面那行说明里：
        // 状态说明有的很长，塞进标题会被截断成半句。
        switch loginState {
        case .on:
            dots[0].textColor = .systemGreen
            loginTitle.stringValue = "① 开机自启：已自动生效"
            loginHint.stringValue = "已在启动时自动登记到系统「登录项 → 打开时」；之后想关，到「设置」里关掉即可。"
            loginButton.isHidden = true
        case .pending:
            dots[0].textColor = .systemOrange
            loginTitle.stringValue = "① 开机自启：还没生效"
            loginHint.stringValue = LoginItem.statusText
            loginButton.isHidden = false
            loginButton.title = "重新开启"
        case .disabled:
            dots[0].textColor = .systemOrange
            loginTitle.stringValue = "① 开机自启：等系统放行"
            loginHint.stringValue = LoginItem.statusText
            loginButton.isHidden = false
            loginButton.title = "打开设置确认"
        case .off:
            dots[0].textColor = .tertiaryLabelColor
            loginTitle.stringValue = "① 开机自启：还没生效"
            loginHint.stringValue = "若还没生效，点「开启」登记到系统「登录项 → 打开时」；之后想关到「设置」里关掉即可。"
            loginButton.isHidden = false
            loginButton.title = "开启"
        }

        if plugged && trusted && loginState == .on && !finished {
            finished = true
            refreshTimer?.invalidate()
            doneHandler()
        }
    }

    /// 主动关窗也算「看过了」：不这么做的话，点红叉跳过的人下次开机还会被再弹一次
    var onClose: (() -> Void)?

    func windowWillClose(_ notification: Notification) {
        refreshTimer?.invalidate()
        refreshTimer = nil
        Store.shared.mutate { $0.didOnboard = true }
        onClose?()
    }
}
