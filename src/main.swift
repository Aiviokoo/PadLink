//
//  PadLink - 让 iPad 通过系统随航自动成为 Mac 的第二块屏幕
//  独立实现版：只使用 macOS 公开能力，不包含任何第三方应用的代码或授权组件
//
//  这个文件管什么：底座零件——日志、设置存取、系统探测、随航控制、防熄屏、锁屏遮罩、登录项、看门狗。
//  从哪看起：
//    Log —— 日志格式与 2MB 自动分卷
//    Store / Settings —— 设置怎么写盘（原子写，坏文件另存 .bad）
//    SystemProbe —— USB、随航设备、屏幕的判定口径（改连接逻辑前必看这里）
//    SidecarController —— 真正调系统随航接口的地方
//  提示：两个文件合计约 7000 行，先在文件里搜 MARK 定位到段落，再往回读。
//

import AppKit
import ApplicationServices
import Darwin
import IOKit
import IOKit.pwr_mgt
import ServiceManagement
import LocalAuthentication

// MARK: - 设备名规范化与匹配

/// 设备名比较前的统一口径：NFC 规范化、去首尾空白、清掉不可见/控制字符、压缩内部空白、转小写。
/// 名字只用于显示和匹配；认同一台设备优先用稳定 ID。
enum DeviceName {
    /// 规范化后的可比较形式
    static func normalized(_ name: String) -> String {
        let nfc = name.precomposedStringWithCanonicalMapping
        var chars: [Character] = []
        for ch in nfc {
            let scalars = Array(ch.unicodeScalars)
            let isCtrl = scalars.allSatisfy { s in
                s.value <= 0x1F || s.value == 0x7F || (s.value >= 0x80 && s.value <= 0x9F)
            }
            if isCtrl { continue }
            if ch.isWhitespace { chars.append(" "); continue }
            let isInvisible = scalars.allSatisfy { s in
                s.value == 0xFEFF || s.value == 0x200B || s.value == 0x200C || s.value == 0x200D
                    || (s.value >= 0xFE00 && s.value <= 0xFE0F)
            }
            if scalars.count == 1 && isInvisible { continue }
            chars.append(ch)
        }
        return String(chars)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()
    }

    /// 两台设备的名字是否指向同一台（规范化后相等）
    static func matches(_ a: String, _ b: String) -> Bool {
        normalized(a) == normalized(b)
    }

    /// 菜单兜底用的关键词：整段名字 + 按空白拆开的片段，短词更容易在标题里命中
    static func keywords(_ name: String) -> [String] {
        let full = normalized(name)
        guard !full.isEmpty else { return [] }
        var parts = full.components(separatedBy: .whitespaces).filter { $0.count >= 2 }
        if !parts.contains(full) { parts.insert(full, at: 0) }
        return parts
    }
}

// MARK: - 基础常量

let kAppName = "PadLink"
let kAppVersion = "1.8.61"
let kAppBuild = "266"

// MARK: - 日志

final class Log {
    static let shared = Log()
    private let queue = DispatchQueue(label: "padlink.log")
    private var handle: FileHandle?
    private var bytes: Int64 = 0
    private let maxBytes: Int64 = 2_000_000
    let dir: URL

    /// 日志时间戳：保留 UTC 便于跨时区比对，括号里补本地时间，报问题时不用心算（1.8.27）
    private let localTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private func stamp() -> String {
        let now = Date()
        return "\(ISO8601DateFormatter().string(from: now)) (\(localTimeFormatter.string(from: now)))"
    }

    init() {
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
        dir = base.appendingPathComponent("Logs/PadLink", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("padlink.log")
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil)
        }
        // 超过 2MB 就把旧日志留一份 padlink.log.1（不是直接清空，历史还在）
        let startSize = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
        if startSize > maxBytes { rotateFile() }
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: file)
        _ = try? handle?.seekToEnd()
        bytes = startSize > maxBytes ? 0 : startSize
    }

    /// 日志写到上限就分卷：当前文件改名为 .1，新开一个继续写
    private func rotateIfNeeded() {
        guard bytes > maxBytes else { return }
        handle?.closeFile()
        rotateFile()
        let file = dir.appendingPathComponent("padlink.log")
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: file)
        bytes = 0
    }

    private func rotateFile() {
        let fm = FileManager.default
        let file = dir.appendingPathComponent("padlink.log")
        let old = dir.appendingPathComponent("padlink.log.1")
        try? fm.removeItem(at: old)
        try? fm.moveItem(at: file, to: old)
    }

    /// 退出前的关键日志用同步写，否则进程结束得太快，队列里的内容来不及落盘
    func writeSync(_ message: String) {
        let ts = stamp()
        let line = "[\(ts)] \(message)\n"
        queue.sync {
            guard let handle = self.handle else { return }
            if let data = line.data(using: .utf8) {
                handle.write(data)
                self.bytes += Int64(data.count)
                self.rotateIfNeeded()
            }
        }
    }

    func write(_ message: String) {
        let ts = stamp()
        let line = "[\(ts)] \(message)\n"
        queue.async { [weak self] in
            guard let self, let handle = self.handle else { return }
            if let data = line.data(using: .utf8) {
                handle.write(data)
                self.bytes += Int64(data.count)
                self.rotateIfNeeded()
            }
        }
    }

    /// 取最近若干行：当前日志不够长时，把分卷出去的上一份接在前面。
    /// 走写队列同步，避免和后台写并发时读到半行。
    func tailAcross(_ lines: Int) -> String {
        queue.sync {
            var text = ""
            let old = dir.appendingPathComponent("padlink.log.1")
            if let prev = try? String(contentsOf: old, encoding: .utf8) { text += prev }
            if let now = try? String(contentsOf: dir.appendingPathComponent("padlink.log"), encoding: .utf8) { text += now }
            return text.split(separator: "\n").suffix(lines).joined(separator: "\n")
        }
    }

}

func log(_ s: String) { Log.shared.write(s) }

/// 截图类自检开关的落盘路径：
/// `--xxx` 后面跟了自定义路径就用它，没跟就用默认路径。
func screenshotPath(default defaultPath: String) -> String {
    let last = CommandLine.arguments.last ?? ""
    return last.hasPrefix("--") ? defaultPath : last
}


// MARK: - 设置存储

/// 一台随航设备的最小身份：identifier 用来区分同名 iPad，name 只负责显示。
struct IPadDevice: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var model: String?
    var lastSeen: Date?

    /// lastSeen 每次扫描都会变；它不算设备身份，否则“没变化”也会被当成变化反复写设置。
    static func == (lhs: IPadDevice, rhs: IPadDevice) -> Bool {
        lhs.id == rhs.id && DeviceName.matches(lhs.name, rhs.name) && lhs.model == rhs.model
    }
}

/// 多 iPad 是可选模块：整个结构不存在时，PadLink 继续走原来的单 iPad 逻辑。
struct MultiIPadSettings: Codable {
    var enabled: Bool = false
    var knownIPads: [IPadDevice] = []
    var preferredIPadID: String?
}

struct Settings: Codable {
    var ipadName: String = "iPad"
    /// nil 表示从未启用多 iPad；此时所有旧路径原样运行。
    var multiIPad: MultiIPadSettings?
    var autoConnect: Bool = true
    var preventSleep: Bool = true
    var hotCorner: String = "off"      // off / tl / tr / bl / br
    var hotCornerEnabled: Bool = false
    // 锁屏时再按「锁屏」快捷键：勾上=直接解锁（不验证），默认关（等于这层锁能被按键绕开）
    var quickUnlockByShortcut: Bool = false
    // 只有 iPad 一块屏时，手动断开前先锁屏：防止别人按「断开→连接」把已锁的桌面又亮出来
    var autoLockOnDisconnect: Bool = false
    // 只有 iPad 一块屏时，断开前那次确认弹窗是否不再弹（默认 false＝照常问）
    var skipDisconnectConfirm: Bool = false
    // 无显示器模式：没有实体屏幕时，用虚拟屏撑住系统渲染
    var headlessMode: Bool = false
    // 无头 MacBook 模式：内屏损坏/不亮但系统仍枚举内置屏时，强制 iPad 当主屏，其余显示器镜像 iPad
    var headlessMacBookMode: Bool = false
    var virtualWidth: Int = 1440
    var virtualHeight: Int = 1080
    // Wi-Fi 侧探测与断线恢复
    var autoConnectWiFi: Bool = true
    // 有外接屏时拔掉线，仍然用 Wi-Fi 继续连 iPad（默认关：拔线就断开，只留外接屏）
    var keepWiFiOnUnplug: Bool = false
    // 没接外接屏时，拔掉 iPad 线后自动改用 Wi-Fi 连接（默认关；关掉＝拔线保持断开，iPad 可以睡）
    var headlessWiFiOnUnplug: Bool = false
    var autoReconnect: Bool = true
    // 菜单快捷键：action -> 规格串（如 "cmd+c"；空串表示该功能不设快捷键）
    var shortcuts: [String: String] = [:]
    // 首次启动的权限引导是否已经弹过（只弹一次，避免每次开机都烦人）
    var didOnboard: Bool = false
    // 是否已经提示过清理挂着的安装包（只提示一次，避免每次启动都弹）
    var didOfferInstallerCleanup: Bool = false
    // 是否已经做过一次“空值/默认 iPad”自动预填；做过就不再自动改，避免覆盖用户后来手填的名字
    var ipadNameAutoFilled: Bool = false

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ipadName = (try? container.decode(String.self, forKey: .ipadName)) ?? "iPad"
        multiIPad = try? container.decode(MultiIPadSettings.self, forKey: .multiIPad)
        autoConnect = (try? container.decode(Bool.self, forKey: .autoConnect)) ?? true
        preventSleep = (try? container.decode(Bool.self, forKey: .preventSleep)) ?? true
        hotCorner = (try? container.decode(String.self, forKey: .hotCorner)) ?? "off"
        hotCornerEnabled = (try? container.decode(Bool.self, forKey: .hotCornerEnabled)) ?? false
        quickUnlockByShortcut = (try? container.decode(Bool.self, forKey: .quickUnlockByShortcut)) ?? false
        autoLockOnDisconnect = (try? container.decode(Bool.self, forKey: .autoLockOnDisconnect)) ?? false
        skipDisconnectConfirm = (try? container.decode(Bool.self, forKey: .skipDisconnectConfirm)) ?? false
        headlessMode = (try? container.decode(Bool.self, forKey: .headlessMode)) ?? false
        headlessMacBookMode = (try? container.decode(Bool.self, forKey: .headlessMacBookMode)) ?? false
        let decodedWidth = (try? container.decode(Int.self, forKey: .virtualWidth)) ?? 1440
        let decodedHeight = (try? container.decode(Int.self, forKey: .virtualHeight)) ?? 1080
        // 手改/旧配置里的负数或超大值不能直接进 UInt32(width)；先兜成默认，
        // 创建虚拟屏时还有第二道 clamp。
        virtualWidth = (1...8192).contains(decodedWidth) ? decodedWidth : 1440
        virtualHeight = (1...8192).contains(decodedHeight) ? decodedHeight : 1080
        autoConnectWiFi = (try? container.decode(Bool.self, forKey: .autoConnectWiFi)) ?? true
        autoReconnect = (try? container.decode(Bool.self, forKey: .autoReconnect)) ?? true
        keepWiFiOnUnplug = (try? container.decode(Bool.self, forKey: .keepWiFiOnUnplug)) ?? false
        headlessWiFiOnUnplug = (try? container.decode(Bool.self, forKey: .headlessWiFiOnUnplug)) ?? false
        shortcuts = (try? container.decode([String: String].self, forKey: .shortcuts)) ?? [:]
        didOnboard = (try? container.decode(Bool.self, forKey: .didOnboard)) ?? false
        didOfferInstallerCleanup = (try? container.decode(Bool.self, forKey: .didOfferInstallerCleanup)) ?? false
        ipadNameAutoFilled = (try? container.decode(Bool.self, forKey: .ipadNameAutoFilled)) ?? false
    }
}

final class Store {
    static let shared = Store()
    let dir: URL
    let file: URL
    // settings 是跨线程读的结构体；用递归锁收口，避免以后把状态挪到后台时打架。
    private let lock = NSRecursiveLock()
    private var settingsStorage = Settings()

    var settings: Settings {
        lock.lock()
        defer { lock.unlock() }
        return settingsStorage
    }

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        dir = base.appendingPathComponent("PadLink", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appendingPathComponent("settings.json")
        guard let data = try? Data(contentsOf: file) else { return }
        if let decoded = try? JSONDecoder().decode(Settings.self, from: data) {
            settingsStorage = decoded
        } else {
            // 解不开多半是手改坏了：把坏文件留一份再回默认，别让用户设置无声消失（1.5.43）
            let bad = dir.appendingPathComponent("settings.json.bad")
            try? FileManager.default.removeItem(at: bad)
            try? FileManager.default.copyItem(at: file, to: bad)
            try? FileManager.default.removeItem(at: file)
            log("设置文件解不开，已另存为 settings.json.bad 并回到默认值")
        }
    }

    func save() {
        lock.lock()
        let snapshot = settingsStorage
        lock.unlock()
        persist(snapshot)
    }

    func mutate(_ block: (inout Settings) -> Void) {
        lock.lock()
        block(&settingsStorage)
        let snapshot = settingsStorage
        lock.unlock()
        persist(snapshot)
    }

    private func persist(_ snapshot: Settings) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(snapshot) {
            // 原子写：写到临时文件再替换，断电或崩溃时不会留下半个 JSON（1.5.43）
            do {
                try data.write(to: file, options: [.atomic])
            } catch {
                log("设置写入失败：\(error.localizedDescription)")
            }
        }
        NotificationCenter.default.post(name: .settingsChanged, object: nil)
    }
}

extension Notification.Name {
    static let settingsChanged = Notification.Name("padlink.settingsChanged")
}

// MARK: - 系统状态探测

struct USBDevice {
    let name: String
    let serial: String?
    let vendorID: Int?
    let productID: Int?
}

enum SystemProbe {

    /// 读取当前所有 USB 设备（公开 IORegistry，无需额外权限）
    /// 开机早期 USB 属性可能还没补齐：产品名字段为空时，依次退到
    /// kUSBProductString 和 IORegistry 条目名，避免把整台 iPad 漏掉。
    static func usbDevices() -> [USBDevice] {
        var result: [USBDevice] = []
        var seenServices = Set<io_service_t>()
        var seenKeys = Set<String>()
        for className in ["IOUSBHostDevice", "IOUSBDevice"] {
            guard let matching = IOServiceMatching(className) else { continue }
            var iterator: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
                continue
            }
            while case let service = IOIteratorNext(iterator), service != 0 {
                defer { IOObjectRelease(service) }
                guard seenServices.insert(service).inserted else { continue }
                var propsRef: Unmanaged<CFMutableDictionary>?
                guard IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                      let dict = propsRef?.takeRetainedValue() as? [String: Any] else { continue }
                var name = (dict["USB Product Name"] as? String) ?? ""
                if name.isEmpty { name = (dict["kUSBProductString"] as? String) ?? "" }
                if name.isEmpty {
                    var buffer = [CChar](repeating: 0, count: 128)
                    let kr = buffer.withUnsafeMutableBufferPointer { ptr in
                        IORegistryEntryGetName(service, ptr.baseAddress!)
                    }
                    if kr == KERN_SUCCESS { name = String(cString: buffer) }
                }
                // 条目名通常形如「iPad@01100000」，contains("ipad") 仍能认出来。
                if name.isEmpty { continue }
                let serial = (dict["USB Serial Number"] as? String)
                    ?? (dict["kUSBSerialNumberString"] as? String)
                let vendorID = (dict["idVendor"] as? NSNumber)?.intValue
                let productID = (dict["idProduct"] as? NSNumber)?.intValue
                // 同一个物理设备可能同时以 IOUSBHostDevice / IOUSBDevice 出现，
                // 用业务字段去重，避免 probe 和启动日志重复两遍。
                let key = "\(name)|\(serial ?? "")|\(vendorID ?? -1)|\(productID ?? -1)"
                guard seenKeys.insert(key).inserted else { continue }
                result.append(USBDevice(
                    name: name,
                    serial: serial,
                    vendorID: vendorID,
                    productID: productID
                ))
            }
            IOObjectRelease(iterator)
        }
        return result
    }

    /// 随航的有线链路会在系统里新建一个活动网卡，通常拿到 169.254.* 链路本地地址。
    /// 网卡名不固定：同一台 Mac 上可能从 en6 变成 en9，所以按地址扫，不写死名字。
    static func hasActiveLinkLocalInterface() -> Bool {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let head = first else { return false }
        defer { freeifaddrs(head) }
        var current: UnsafeMutablePointer<ifaddrs>? = head
        while let p = current {
            defer { current = p.pointee.ifa_next }
            let name = String(cString: p.pointee.ifa_name)
            guard name.hasPrefix("en") else { continue }
            guard let addr = p.pointee.ifa_addr, addr.pointee.sa_family == AF_INET else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                                     &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            guard result == 0 else { continue }
            if String(cString: host).hasPrefix("169.254.") { return true }
        }
        return false
    }

    /// iPad 在 USB 上：优先看 Apple 厂商号（0x05AC），避免第三方设备名字里带「iPad」被误判。
    /// 读不到厂商号时只认产品名恰好是「ipad」或设置里的设备名，不再用任意子串兜底。
    /// sidecarNames 是随航接口里的设备名：iPad 改名后 USB 产品名可能完全不含 iPad，
    /// 只有接口里唯一一台、且名字与 USB 产品名对得上时才认，避免把 iPhone 误判成 iPad。
    static func hasIPadOnUSB(matching ipadName: String, sidecarNames: [String] = []) -> Bool {
        // 正常插拔先走 IORegistry：几十毫秒就能看到设备，插回立刻触发。
        // 旧版就是这条快路径；不要每次都先问随航私有接口，否则轮询会被它拖慢。
        let appleVendorID = 1452 // 0x05AC
        let sidecar = sidecarNames
            .map { DeviceName.normalized($0) }
            .filter { !$0.isEmpty }
        let usbFound = usbDevices().contains { device in
            let n = DeviceName.normalized(device.name)
            let configured = DeviceName.normalized(ipadName)
            let strictName = n == "ipad" || (!configured.isEmpty && DeviceName.matches(device.name, ipadName))
            let sidecarMatch = sidecar.count == 1 && DeviceName.matches(device.name, sidecar[0])
            guard strictName || n.contains("ipad") || sidecarMatch else { return false }
            if let vendor = device.vendorID { return vendor == appleVendorID }
            return strictName || sidecarMatch
        }
        if usbFound { return true }

        // 只有刚开机、USB 还没枚举出来时，才用 Sidecar 状态兜底。
        // 这样既保留“带线开机也能认出来”，又不会让正常插拔多等私有接口。
        guard ProcessInfo.processInfo.systemUptime < 600 else { return false }
        return SidecarBridge.shared.isWired(ipadName: ipadName)
    }

    /// 当前所有屏幕名称（含随航的 iPad 屏）
    static func screenNames() -> [String] {
        NSScreen.screens.map { $0.localizedName }
    }

    /// 判据统一在 DisplayUtil.sidecarScreen 里，这里只是“有没有”的布尔版，
    /// 免得同一个规则写三遍、改一处漏两处（1.5.26）
    static func hasIPadDisplay(matching ipadName: String) -> Bool {
        if DisplayUtil.sidecarScreen() != nil { return true }
        // 镜像态副屏不在 NSScreen 列表里：在线但 inactive、且镜像着另一块在线屏的，
        // 排除 Mac 内置屏（合盖时内置屏也会 inactive 镜像外接屏），其余视为随航残留屏。
        let online = DisplayUtil.onlineDisplayIDs()
        for id in online {
            guard CGDisplayIsBuiltin(id) == 0, CGDisplayIsActive(id) == 0 else { continue }
            let mirrorOf = CGDisplayMirrorsDisplay(id)
            if mirrorOf != 0, online.contains(mirrorOf) { return true }
        }
        return false
    }
}

// MARK: - 辅助功能封装（用于操作系统「显示器」菜单）

/// 系统在设备侧出错时会自己弹「无法连接 "iPad" / 设备已断开」，窗口不属于 PadLink。
/// 这类窗是系统代理的模态窗，辅助功能读不进去（返回 -25204），所以改成：
/// 先记下调用前的窗口清单，出错后只盯「新冒出来的小窗」，直接点它底部的「好」。
enum SystemAlertMute {
    private static var lastNotifyKill = Date(timeIntervalSince1970: 0)
    /// 「跳过非 iPad 提示窗」每条窗口只记一次：这是 4 秒一轮的扫描，
    /// 逐轮记会把日志撑到几 MB（实测 16295 行里 11208 行是这句，1.8.41 修）
    private static var loggedSkipIDs = Set<Int>()
    struct WinInfo { let id: Int; let pid: Int; let rect: CGRect; let owner: String; let name: String }

    private static func snapshot() -> [Int: WinInfo] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var out: [Int: WinInfo] = [:]
        for w in list {
            let id = w[kCGWindowNumber as String] as? Int ?? 0
            let pid = w[kCGWindowOwnerPID as String] as? Int ?? 0
            let b = w[kCGWindowBounds as String] as? [String: CGFloat] ?? [:]
            guard let r = CGRect(dictionaryRepresentation: b as CFDictionary) else { continue }
            let owner = w[kCGWindowOwnerName as String] as? String ?? ""
            let name = w[kCGWindowName as String] as? String ?? ""
            out[id] = WinInfo(id: id, pid: pid, rect: r, owner: owner, name: name)
        }
        return out
    }

    /// 给外部用的窗口快照（插线那一刻的基线）
    static func snapshotPublic() -> [Int: WinInfo] { snapshot() }

    /// 给自检用的判断入口（--alertprobe）
    static func isIPadAlertPublic(_ info: WinInfo) -> Bool { isIPadAlert(info) }

    /// 这类「无法连接 iPad／设备已断开」的提示窗由 UserNotificationCenter 弹出，尺寸 410×352。
    /// 绝不能动用户的鼠标：优先用辅助功能按它的「好」，按不到就让 UserNotificationCenter 自己收走窗口。
    @discardableResult
    static func closeAlertWindows(_ before: [Int: WinInfo]? = nil) -> Int {
        let base = before ?? [:]
        let now = snapshot()
        var closed = 0
        for (_, info) in now where base[info.id] == nil {
            guard info.pid != Int(getpid()) else { continue }
            guard info.rect.width >= 300, info.rect.width <= 640,
                  info.rect.height >= 180, info.rect.height <= 520 else { continue }
            // 必须确认这就是“随航连不上”的那种系统提示窗，避免把别的程序/别的通知按掉
            guard isIPadAlert(info) else {
                if loggedSkipIDs.insert(info.id).inserted, loggedSkipIDs.count <= 400 {
                    log("跳过非 iPad 提示窗（归属：\(info.owner.isEmpty ? "未知" : info.owner) \(Int(info.rect.width))x\(Int(info.rect.height))）")
                }
                continue
            }
            if closeByAX(pid: info.pid) {
                closed += 1
                log("已用辅助功能收走系统提示窗\(Int(info.rect.width))x\(Int(info.rect.height))（\(info.owner)）")
            } else if snapshot()[info.id] == nil {
                // 按完窗口就没了：AX 的返回值有时来不及回来（进程当场退出），别把成功记成失败
                closed += 1
                log("已收走系统提示窗\(Int(info.rect.width))x\(Int(info.rect.height))（\(info.owner)，按完即关）")
            } else if let app = NSRunningApplication(processIdentifier: pid_t(info.pid)),
                      app.bundleIdentifier?.contains("UserNotificationCenter") == true {
                let now = Date()
                if now.timeIntervalSince(lastNotifyKill) < 3 { return closed }
                lastNotifyKill = now
                app.terminate()
                closed += 1
                log("辅助功能按不到，改为让通知中心收回提示窗")
            }
        }
        return closed
    }

    /// 是不是「无法连接 iPad／设备已断开」这类系统提示窗
    /// 判据：标题里写明，或归属是系统通知中心/随航代理（读窗内文字确认）
    private static func isIPadAlert(_ info: WinInfo) -> Bool {
        let keywords = ["iPad", "ipad", "随航", "Sidecar", "无法连接", "设备已断开",
                        "Unable to Connect"]
        // 标题里就写明了的，直接认
        if keywords.contains(where: { info.name.contains($0) }) { return true }
        // 归属是系统通知中心或随航代理（Sidecar 的「Unable to Connect」不归通知中心，
        // 1.8.40 之前只认通知中心，于是这类窗一直按不掉、堆成一屏，1.8.41 修）
        if isSystemAlertOwner(info) {
            if axTextHasKeyword(pid: info.pid, keywords: keywords) { return true }
            // 系统代理弹的模态窗辅助功能读不进去（-25204）：归属已经是随航代理、尺寸也对，按它是
            return info.owner.lowercased().contains("sidecar") && AX.lastError != .success
        }
        return false
    }

    /// 系统提示窗的归属：通知中心、随航显示代理
    private static func isSystemAlertOwner(_ info: WinInfo) -> Bool {
        let owner = info.owner.lowercased()
        if owner.contains("notificationcenter") || owner.contains("sidecar") { return true }
        if let app = NSRunningApplication(processIdentifier: pid_t(info.pid)),
           let bid = app.bundleIdentifier?.lowercased() {
            return bid.contains("notificationcenter") || bid.contains("sidecar")
        }
        return false
    }

    /// 读某个进程窗口里的文字（标题/值/描述），看有没有关键词
    private static func axTextHasKeyword(pid: Int, keywords: [String]) -> Bool {
        let app = AXUIElementCreateApplication(pid_t(pid))
        let wins = (AX.value(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        var budget = 80   // 最多看 80 个节点，别为了一个弹窗扫太久
        for w in wins {
            if textHit(w, keywords: keywords, budget: &budget, depth: 0) { return true }
        }
        return false
    }

    private static func textHit(_ element: AXUIElement, keywords: [String], budget: inout Int, depth: Int) -> Bool {
        if depth > 6 || budget <= 0 { return false }
        budget -= 1
        for attr in [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute] {
            if let t = AX.string(element, attr), keywords.contains(where: { t.contains($0) }) { return true }
        }
        for child in AX.children(element) {
            if textHit(child, keywords: keywords, budget: &budget, depth: depth + 1) { return true }
        }
        return false
    }

    /// 只读、只按按钮，不移动鼠标
    private static func closeByAX(pid: Int) -> Bool {
        let app = AXUIElementCreateApplication(pid_t(pid))
        let wins = (AX.value(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        for w in wins {
            if let btn = findButton(w, titles: ["好", "OK", "确定"]) {
                if AX.press(btn) { return true }
            }
        }
        return false
    }

    private static func findButton(_ element: AXUIElement, titles: [String], depth: Int = 0) -> AXUIElement? {
        if depth > 8 { return nil }
        if AX.role(element) == "AXButton" {
            let t = AX.string(element, kAXTitleAttribute) ?? ""
            let d = AX.string(element, kAXDescriptionAttribute) ?? ""
            if titles.contains(where: { t.contains($0) || d.contains($0) }) { return element }
        }
        for c in AX.children(element) {
            if let b = findButton(c, titles: titles, depth: depth + 1) { return b }
        }
        return nil
    }

    /// 盯一段时间，反复扫（含已经开着的）
    @discardableResult
    static func dismissNew(before: [Int: WinInfo]? = nil, seconds: Double = 8) -> Int {
        let base = before
        let deadline = Date().addingTimeInterval(seconds)
        var total = 0
        repeat {
            let closed = closeAlertWindows(base)
            total += closed
            if closed == 0 { Thread.sleep(forTimeInterval: 0.4) }
        } while Date() < deadline
        return total
    }

}

enum AX {
    private static let errorLock = NSLock()
    private static var storedError: AXError = .success
    static var lastError: AXError {
        get {
            errorLock.lock()
            defer { errorLock.unlock() }
            return storedError
        }
        set {
            errorLock.lock()
            defer { errorLock.unlock() }
            storedError = newValue
        }
    }

    /// AX 返回值不一定是 AXUIElement（也可能为 nil）；先查 CF 类型，避免直接强转崩溃。
    static func element(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }

    /// 坐标/尺寸属性同理：不是 AXValue 就不交给 AXValueGetValue。
    static func axValue(_ value: CFTypeRef?) -> AXValue? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXValue.self)
    }

    static func point(_ value: CFTypeRef?) -> CGPoint? {
        guard let ax = axValue(value) else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(ax, .cgPoint, &p) ? p : nil
    }

    static func size(_ value: CFTypeRef?) -> CGSize? {
        guard let ax = axValue(value) else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(ax, .cgSize, &s) ? s : nil
    }

    static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var out: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &out)
        lastError = err
        return err == .success ? out : nil
    }

    static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        value(element, attribute) as? String
    }

    static func children(_ element: AXUIElement) -> [AXUIElement] {
        (value(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    static func press(_ element: AXUIElement) -> Bool {
        AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    static func role(_ element: AXUIElement) -> String {
        string(element, kAXRoleAttribute) ?? "?"
    }

    /// 屏幕坐标处的元素（用于读取不可枚举的弹出菜单）
    static func element(at point: CGPoint) -> AXUIElement? {
        var hit: AXUIElement?
        let systemWide = AXUIElementCreateSystemWide()
        let err = AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hit)
        lastError = err
        return err == .success ? hit : nil
    }

    static func attributeNames(_ element: AXUIElement) -> [String] {
        var out: CFArray?
        guard AXUIElementCopyAttributeNames(element, &out) == .success else { return [] }
        return (out as? [String]) ?? []
    }

    static func label(_ element: AXUIElement) -> String {
        let parts = [string(element, kAXDescriptionAttribute),
                     string(element, kAXTitleAttribute),
                     string(element, kAXHelpAttribute)]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        return parts.joined(separator: "|")
    }

    /// 递归收集菜单项（最多 depth 层），返回 (元素, 标题)
    static func collectMenuItems(from element: AXUIElement, depth: Int, maxDepth: Int = 4) -> [(AXUIElement, String)] {
        var found: [(AXUIElement, String)] = []
        for child in children(element) {
            let title = label(child)
            let role = string(child, kAXRoleAttribute) ?? ""
            if role == kAXMenuItemRole || role == kAXMenuBarItemRole {
                found.append((child, title))
            }
            if depth < maxDepth {
                found.append(contentsOf: collectMenuItems(from: child, depth: depth + 1, maxDepth: maxDepth))
            }
        }
        return found
    }
}

// MARK: - 随航连接控制

final class SidecarController {

    enum ConnectOutcome {
        case connected
        case needsPermission
        case menuNotFound(String)
        case deviceItemNotFound(String)
        /// 设备被占用（残留会话没释放）：自动重连不弹菜单、不撞菜单栏，走长冷却退避
        case busy(String)
        case failed(String)
    }

    /// 申请辅助功能权限（首次会弹系统提示）
    @discardableResult
    func ensureAccessibility(prompt: Bool) -> Bool {
        if AXIsProcessTrusted() { return true }
        guard prompt else { return false }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// 找到系统菜单栏里「屏幕镜像 / 显示器」那个图标
    /// macOS 26/27 起状态图标由 com.apple.MenuBarAgent 承载，Control Center 不再暴露 AXExtrasMenuBar
    private func displayMenuBarItem() -> AXUIElement? {
        let preferred = ["屏幕镜像", "显示器", "显示", "Displays", "Display", "Screen Mirroring", "Mirroring", "镜像"]

        func match(_ item: AXUIElement) -> AXUIElement? {
            let label = AX.label(item)
            for kw in preferred where label.range(of: kw, options: .caseInsensitive) != nil { return item }
            return nil
        }

        // 路径一：MenuBarAgent（当前系统）
        if let agent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent").first {
            let app = AXUIElementCreateApplication(agent.processIdentifier)
            if let barValue = AX.value(app, "AXExtrasMenuBar"),
               let bar = AX.element(barValue) {
                for group in AX.children(bar) {
                    for child in AX.children(group) {
                        if let hit = match(child) {
                            log("使用菜单栏图标：\(AX.label(hit))")
                            return hit
                        }
                    }
                }
            }
        }

        // 路径二：旧系统 ControlCenter
        if let cc = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.controlcenter").first {
            let app = AXUIElementCreateApplication(cc.processIdentifier)
            if let barValue = AX.value(app, "AXExtrasMenuBar"),
               let bar = AX.element(barValue) {
                for item in AX.children(bar) {
                    if let hit = match(item) {
                        log("使用菜单栏图标（ControlCenter）：\(AX.label(hit))")
                        return hit
                    }
                }
            }
        }
        // 路径三：名字读不到（实测 ControlCenter 重启后标签会变空）时，逐个点开试探
        return probeDisplayMenuBarItem()
    }

    // MARK: - 直接调系统随航接口（不点菜单、不弹面板）

    private static let sidecarHandle: UnsafeMutableRawPointer? =
        dlopen("/System/Library/PrivateFrameworks/SidecarCore.framework/SidecarCore", RTLD_LAZY)

    private func sidecarManager() -> NSObject? {
        guard SidecarController.sidecarHandle != nil,
              let cls = NSClassFromString("SidecarDisplayManager") as? NSObject.Type else { return nil }
        return cls.perform(Selector(("sharedManager")))?.takeUnretainedValue() as? NSObject
    }

    private func sidecarDevices() -> [NSObject] {
        guard let mgr = sidecarManager() else { return [] }
        let sel = Selector(("devices"))
        guard mgr.responds(to: sel),
              let devs = mgr.perform(sel)?.takeUnretainedValue() as? [NSObject] else { return [] }
        return devs
    }

    private func deviceName(_ d: NSObject) -> String {
        let sel = NSSelectorFromString("name")
        guard d.responds(to: sel) else { return "" }
        return (d.perform(sel)?.takeUnretainedValue() as? String) ?? ""
    }

    private func deviceIdentifier(_ d: NSObject) -> String {
        let sel = Selector(("identifier"))
        guard d.responds(to: sel),
              let value = d.perform(sel)?.takeUnretainedValue() else { return "" }
        if let text = value as? String { return text }
        if let uuid = value as? UUID { return uuid.uuidString }
        if let uuid = value as? NSUUID { return uuid.uuidString }
        return String(describing: value)
    }

    private func deviceModel(_ d: NSObject) -> String? {
        let sel = Selector(("model"))
        guard d.responds(to: sel) else { return nil }
        return d.perform(sel)?.takeUnretainedValue() as? String
    }

    /// 接口当前能看到的随航设备（带稳定 ID 与型号）
    func apiDevices() -> [IPadDevice] {
        sidecarDevices().compactMap { d in
            let id = deviceIdentifier(d)
            guard !id.isEmpty else { return nil }
            return IPadDevice(id: id, name: deviceName(d), model: deviceModel(d), lastSeen: Date())
        }
    }

    /// 接口当前能看到的随航设备名
    func apiDeviceNames() -> [String] {
        sidecarDevices().map { deviceName($0) }
    }

    /// Sidecar 设备的 status 低位标记：0x4 = 有线，0x2 = 无线。
    /// 只对唯一匹配的设备生效；多台 iPad 且名字对不上时不猜。
    /// 只看有线位：开机 USB 还没枚举时专用；正常拔线判断不能单独用它（0x4 拔线后不归零）。
    func isWiredStatus(ipadName: String) -> Bool {
        let devs = sidecarDevices()
        let matches = devs.filter { DeviceName.matches(deviceName($0), ipadName) }
        let target: NSObject?
        if matches.count == 1 {
            target = matches[0]
        } else if devs.count == 1 {
            target = devs[0]
        } else {
            target = nil
        }
        guard let d = target, d.responds(to: NSSelectorFromString("status")) else { return false }
        let sel = NSSelectorFromString("status")
        let imp = d.method(for: sel)
        typealias Fn = @convention(c) (AnyObject, Selector) -> UInt64
        let status = unsafeBitCast(imp, to: Fn.self)(d, sel)
        return (status & 0x4) != 0
    }

    /// 当前真的走线：有线位 + 活动的 169.254 链路网卡。
    /// 0x4 拔线后不归零，所以正常拔线判断必须带上网卡条件。
    func isWired(ipadName: String) -> Bool {
        isWiredStatus(ipadName: ipadName) && SystemProbe.hasActiveLinkLocalInterface()
    }

    /// 接口里只有一台设备时返回它的真实名字；两台以上返回 nil，不猜。
    /// 名字可能是「哈哈哈」这类完全不含 iPad 的自定义名，不能靠文字判断。
    func soleDeviceName() -> String? {
        let names = sidecarNames()
        return names.count == 1 ? names[0] : nil
    }

    private func sidecarNames() -> [String] {
        apiDeviceNames()
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// USB 任意 iPad 的候选：唯一一台才返回，两台以上不猜
    enum USBCandidate {
        case unique(String)
        case ambiguous([String])
        case none
    }

    func usbIPadCandidate() -> USBCandidate {
        let names = sidecarNames()
        if names.isEmpty { return .none }
        let iPads = names.filter { $0.lowercased().contains("ipad") }
        if iPads.count == 1 { return .unique(iPads[0]) }
        if names.count == 1 { return .unique(names[0]) }
        return .ambiguous(names)
    }

    /// 接口调用的短重试：刚插线时系统常报「设备已断开」「已被占用」，几秒后就正常
    /// shouldAbort：拔线清理回连专用。USB 一旦插回就返回 true，立刻停止重试，别和 USB 抢会话。
    func apiConnectRetry(ipadName: String, retries: Int = 2, gap: Double = 2.5,
                         settleSeconds: Double = 6.0,
                         shouldAbort: (() -> Bool)? = nil) -> (ok: Bool, info: String) {
        if shouldAbort?() == true { return (false, "已取消") }
        var result = apiConnect(ipadName: ipadName)
        if result.ok {
            // 接口答应了不等于屏已经出来，等它真正挂上再算成功
            for _ in 0..<16 {
                if shouldAbort?() == true { return (false, "已取消") }
                if SystemProbe.hasIPadDisplay(matching: ipadName) { return result }
                Thread.sleep(forTimeInterval: 0.5)
            }
            return result
        }
        var left = retries - 1
        while left > 0 {
            if shouldAbort?() == true { return (false, "已取消") }
            let err = result.info
            let retryable = err.contains("disconnected") || err.contains("超时")
            if !retryable { break }
            // 「设备已断开」多半是系统正在重建会话：先安静等它自己把屏挂出来，
            // 立刻重试反而会把这个正在建的会话打掉（表现为屏闪一下又没）
            log("接口报「\(err)」，先等系统自己把屏挂出来")
            DispatchQueue.global(qos: .utility).async { SystemAlertMute.dismissNew(seconds: 10) }
            // 要连续两次（约 1 秒）都看到屏才算「系统已自行接上」。
            // 早先只查一次就收工，可那时出现的常是只活一秒的过渡屏——判早了的代价是
            // 外层再白等一轮 3.5 秒才认失败（1.5.34 实测整段多花 4.5 秒，1.5.35 修）
            var selfConnectedHits = 0
            let settleTries = max(1, Int(settleSeconds / 0.5))
            for _ in 0..<settleTries {
                if shouldAbort?() == true { return (false, "已取消") }
                Thread.sleep(forTimeInterval: 0.5)
                if SystemProbe.hasIPadDisplay(matching: ipadName) {
                    selfConnectedHits += 1
                    if selfConnectedHits >= 2 {
                        log("系统已自行接上，不用再发指令")
                        return (true, "已通过随航接口发起连接")
                    }
                } else {
                    selfConnectedHits = 0
                }
            }
            log("等了 \(Int(settleSeconds)) 秒仍没屏，再发一次连接指令")
            result = apiConnect(ipadName: ipadName)
            if result.ok {
                for _ in 0..<16 {
                    if shouldAbort?() == true { return (false, "已取消") }
                    if SystemProbe.hasIPadDisplay(matching: ipadName) { return result }
                    Thread.sleep(forTimeInterval: 0.5)
                }
                return result
            }
            left -= 1
        }
        return result
    }

    /// 直接让系统连上 iPad，效果等同系统菜单里点 iPad 那一行，但不用点
    func apiConnect(ipadName: String) -> (ok: Bool, info: String) {
        guard sidecarManager() != nil else { return (false, "接口不可用") }
        let devs = sidecarDevices()
        guard !devs.isEmpty else { return (false, "接口没列出可连设备") }
        let names = devs.map { deviceName($0) }
        guard let device = devs.first(where: { DeviceName.matches(deviceName($0), ipadName) }) else {
            return (false, "接口里没有「\(ipadName)」，只有：\(names.joined(separator: " / "))")
        }
        return apiConnect(device: device, displayName: ipadName)
    }

    /// 按稳定 ID 连接：两台同名 iPad 时，名字会连错，ID 不会。
    func apiConnect(deviceID: String) -> (ok: Bool, info: String) {
        guard sidecarManager() != nil else { return (false, "接口不可用") }
        let devs = sidecarDevices()
        guard let device = devs.first(where: { deviceIdentifier($0) == deviceID }) else {
            return (false, "接口里没有 ID 为 \(deviceID) 的设备")
        }
        return apiConnect(device: device, displayName: deviceName(device))
    }

    private func apiConnect(device: NSObject, displayName: String) -> (ok: Bool, info: String) {
        guard let mgr = sidecarManager() else { return (false, "接口不可用") }
        let sel = Selector(("connectToDevice:completion:"))
        // 私有接口换签名时，responds 先挡一层，别直接 perform 后干等超时。
        guard mgr.responds(to: sel) else {
            return (false, "接口缺少 connectToDevice:completion:")
        }
        var errorText: String?
        let sem = DispatchSemaphore(value: 0)
        let done: @convention(block) (NSError?) -> Void = { err in
            if let err = err { errorText = err.localizedDescription }
            sem.signal()
        }
        // Swift 闭包要桥成 Objective-C block，这里只能强转；前面已确认 selector 存在。
        let block: AnyObject = unsafeBitCast(done, to: AnyObject.self)
        _ = mgr.perform(sel, with: device, with: block)
        if sem.wait(timeout: .now() + 20) == .timedOut { return (false, "接口调用超时") }
        if let e = errorText { return (false, "接口报错：\(e)") }
        return (true, "已通过随航接口发起连接（\(displayName)）")
    }

    /// 直接让系统断开这块 iPad 屏
    func apiDisconnect(ipadName: String) -> Bool {
        guard let devs = sidecarDevices() as [NSObject]?,
              let device = devs.first(where: { DeviceName.matches(deviceName($0), ipadName) }) else { return false }
        return apiDisconnect(device: device)
    }

    /// 按稳定 ID 断开：切换 iPad 时优先用它，避免同名断错。
    func apiDisconnect(deviceID: String) -> Bool {
        guard let devs = sidecarDevices() as [NSObject]?,
              let device = devs.first(where: { deviceIdentifier($0) == deviceID }) else { return false }
        return apiDisconnect(device: device)
    }

    private func apiDisconnect(device: NSObject) -> Bool {
        guard let mgr = sidecarManager() else { return false }
        let sel = Selector(("disconnectFromDevice:completion:"))
        guard mgr.responds(to: sel) else { return false }
        var ok = false
        let sem = DispatchSemaphore(value: 0)
        let done: @convention(block) (NSError?) -> Void = { err in
            ok = (err == nil)
            sem.signal()
        }
        // 同上：闭包桥 block 只能强转，selector 已先校验。
        let block: AnyObject = unsafeBitCast(done, to: AnyObject.self)
        _ = mgr.perform(sel, with: device, with: block)
        _ = sem.wait(timeout: .now() + 15)
        return ok
    }

    /// 给配置对象设一个 int 值（私有类的方法签名是 C 整数，不能用 perform 装箱）
    private func setIntOn(_ obj: NSObject, _ selName: String, _ v: Int32) {
        let sel = Selector(selName)
        guard obj.responds(to: sel) else { return }
        let imp = obj.method(for: sel)
        typealias Fn = @convention(c) (AnyObject, Selector, Int32) -> Void
        unsafeBitCast(imp, to: Fn.self)(obj, sel, v)
    }

    /// 带配置发起连接：配置里指定 displayID（用来让 iPad 挂到某块屏上）
    func apiConnectWithConfig(ipadName: String, masterDisplayID: UInt32, transport: Int32 = 2) -> (ok: Bool, info: String) {
        guard let mgr = sidecarManager() else { return (false, "接口不可用") }
        let devs = sidecarDevices()
        guard let device = devs.first(where: { DeviceName.matches(deviceName($0), ipadName) }) else {
            return (false, "接口里没有「\(ipadName)」")
        }
        guard let cfgCls = NSClassFromString("SidecarDisplayConfig") as? NSObject.Type else {
            return (false, "没有 SidecarDisplayConfig")
        }
        let cfg = cfgCls.init()
        setIntOn(cfg, "setTransport:", transport)
        setIntOn(cfg, "setDisplayID:", Int32(masterDisplayID))
        let sel = Selector(("connectToDevice:withConfig:completion:"))
        guard mgr.responds(to: sel) else {
            return (false, "接口缺少 connectToDevice:withConfig:completion:")
        }
        var errorText: String?
        let sem = DispatchSemaphore(value: 0)
        let done: @convention(block) (NSError?) -> Void = { err in
            if let err = err { errorText = err.localizedDescription }
            sem.signal()
        }
        let block: AnyObject = unsafeBitCast(done, to: AnyObject.self)
        let imp = mgr.method(for: sel)
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject, AnyObject, AnyObject) -> Void
        // selector 已存在，IMP 签名按已知私有方法调用；系统改签名时由 responds 先挡住。
        unsafeBitCast(imp, to: Fn.self)(mgr, sel, device, cfg, block)
        if sem.wait(timeout: .now() + 20) == .timedOut { return (false, "超时") }
        if let e = errorText { return (false, "报错：\(e)") }
        return (true, "已带配置发起连接（displayID=\(masterDisplayID) transport=\(transport)）")
    }

    /// 导出菜单栏每个图标的位置与标签（用于适配「图标标签为空」的系统）
    func menuBarDump() -> String {
        var out = ""
        guard let agent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent").first else { return "没有 MenuBarAgent\n" }
        let app = AXUIElementCreateApplication(agent.processIdentifier)
        guard let barValue = AX.value(app, "AXExtrasMenuBar"),
              let bar = AX.element(barValue) else { return "没有 AXExtrasMenuBar\n" }
        let items = AX.children(bar).flatMap { AX.children($0) }
        out += "图标 \(items.count) 个\n"
        for (i, item) in items.enumerated() {
            let c = iconCenter(item) ?? .zero
            out += "[\(i)] 位置=\(Int(c.x)),\(Int(c.y)) 标签=\(AX.label(item)) 角色=\(AX.role(item))\n"
        }
        return out
    }

    /// 菜单栏图标的文字读不出来时，靠「点开看内容」认出哪个是显示器菜单
    /// 点开「控制中心」，把里面的条目导出来（屏幕镜像被收进控制中心时用）
    func controlCenterDump() -> String {
        var out = ""
        guard let agent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent").first else { return "没有 MenuBarAgent\n" }
        let app = AXUIElementCreateApplication(agent.processIdentifier)
        guard let barValue = AX.value(app, "AXExtrasMenuBar"),
              let bar = AX.element(barValue) else { return "没有 AXExtrasMenuBar\n" }
        let items = AX.children(bar).flatMap { AX.children($0) }
        guard let cc = items.first(where: { AX.label($0).contains("控制中心") || AX.label($0).contains("Control Center") }),
              let center = iconCenter(cc) else { return "没有找到控制中心图标\n" }
        guard openItemMenu(cc, center: center) else { return "没能打开控制中心\n" }
        guard let win = menuWindow(center: center) else { return "打开后没读到窗口\n" }
        let rows = itemsIn(win)
        out += "控制中心条目 \(rows.count) 个：\n"
        for r in rows { out += "  · [\(AX.role(r.element))] \(r.title)\n" }
        _ = AX.press(cc)
        return out
    }

    /// 走控制中心：点开「控制中心」→ 点「屏幕镜像」→ 在设备列表里点搜索关键词那一行
    /// 返回 (点中条目, 各阶段读到的条目)
    func selectViaControlCenter(keywords: [String], logPrefix: String) -> (matched: String?, titles: [String]) {
        guard AXIsProcessTrusted() else { return (nil, []) }
        guard let agent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent").first else { return (nil, []) }
        let app = AXUIElementCreateApplication(agent.processIdentifier)
        guard let barValue = AX.value(app, "AXExtrasMenuBar"),
              let bar = AX.element(barValue) else { return (nil, []) }
        let barItems = AX.children(bar).flatMap { AX.children($0) }
        guard let cc = barItems.first(where: { AX.label($0).contains("控制中心") || AX.label($0).contains("Control Center") }),
              let center = iconCenter(cc) else { return (nil, []) }
        guard openItemMenu(cc, center: center) else { return (nil, []) }
        guard var win = menuWindow(center: center) else {
            _ = AX.press(cc)
            return (nil, [])
        }
        var rows = itemsIn(win)
        guard let mirrorRow = rows.first(where: { $0.title.contains("屏幕镜像") || $0.title.contains("Screen Mirroring") }) else {
            _ = AX.press(cc)
            return (nil, rows.map { $0.title })
        }
        let pressed = pressMenuElement(mirrorRow.element)
        usleep(900_000)
        if let w2 = menuWindow(center: center) { win = w2 }
        rows = itemsIn(win)
        log("\(logPrefix)控制中心·屏幕镜像条目 \(rows.count) 个：\(rows.map { $0.title }.joined(separator: " / "))")
        if let hit = rows.first(where: { item in
            let lower = item.title.lowercased()
            return keywords.contains { lower.contains($0.lowercased()) }
        }) {
            let ok = pressMenuElement(hit.element) || clickElement(hit.element)
            if ok {
                log("\(logPrefix)控制中心点击条目：\(hit.title)")
                return (hit.title, rows.map { $0.title })
            }
        }
        if !pressed { _ = AX.press(cc) }
        return (nil, rows.map { $0.title })
    }

    private func probeDisplayMenuBarItem() -> AXUIElement? {
        guard let agent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent").first else { return nil }
        let app = AXUIElementCreateApplication(agent.processIdentifier)
        guard let barValue = AX.value(app, "AXExtrasMenuBar"),
              let bar = AX.element(barValue) else { return nil }
        let items = AX.children(bar).flatMap { AX.children($0) }
        let markers = ["显示器设置", "镜像或扩展至", "用作扩展显示器", "显示边栏", "显示触控栏", "Sidecar", "iPad"]
        for item in items {
            guard let center = iconCenter(item) else { continue }
            guard openItemMenu(item, center: center) else { continue }
            defer { usleep(100_000) }
            guard let win = menuWindow(center: center) else { continue }
            let titles = itemsIn(win).map { $0.title }
            if titles.contains(where: { t in markers.contains { t.contains($0) } }) {
                log("使用菜单栏图标（按内容识别，标签读不到）")
                _ = AX.press(item)
                usleep(200_000)
                return item
            }
            _ = AX.press(item)
            usleep(200_000)
        }
        return nil
    }
    func point(from text: String) -> CGPoint? {
        let parts = text.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 2 else { return nil }
        return CGPoint(x: parts[0], y: parts[1])
    }

    /// 在指定坐标做一次真实左键点击
    func clickReal(_ pt: CGPoint) {
        let src = CGEventSource(stateID: .hidSystemState)
        CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(80_000)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(150_000)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
    }

    /// 用真实鼠标事件点击状态栏图标，再看菜单是否可读
    func clickProbe() -> String {
        guard let item = displayMenuBarItem() else { return "找不到「屏幕镜像」图标\n" }
        var out = "图标：\(AX.label(item))\n"
        guard let posV = AX.value(item, kAXPositionAttribute),
              let sizeV = AX.value(item, kAXSizeAttribute),
              let pos = AX.point(posV),
              let size = AX.size(sizeV) else { return out + "读不到图标位置\n" }
        let pt = CGPoint(x: pos.x + size.width / 2, y: pos.y + size.height / 2)
        out += "图标位置=\(Int(pos.x)),\(Int(pos.y)) 尺寸=\(Int(size.width))x\(Int(size.height)) 点击点=\(Int(pt.x)),\(Int(pt.y))\n"

        let src = CGEventSource(stateID: .hidSystemState)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(120_000)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
        out += "已发送真实左键点击\n"
        usleep(900_000)

        // 找所有进程里新出现的菜单
        for app in NSWorkspace.shared.runningApplications where app.processIdentifier > 0 {
            let el = AXUIElementCreateApplication(app.processIdentifier)
            let wins = AX.children(AX.element(AX.value(el, kAXWindowsAttribute)) ?? AXUIElementCreateSystemWide())
            for w in wins {
                let items = AX.collectMenuItems(from: w, depth: 0, maxDepth: 5)
                if !items.isEmpty {
                    out += "窗口[\(app.localizedName ?? "?")] \(AX.role(w)) 条目 \(items.count)：\n"
                    for (_, t) in items.prefix(40) { out += "    · \(t)\n" }
                } else if AX.role(w) == "AXMenu" || AX.role(w) == "AXPopover" {
                    out += "窗口[\(app.localizedName ?? "?")] \(AX.role(w)) 子=\(AX.children(w).count)\n"
                }
            }
        }
        let sys = AXUIElementCreateSystemWide()
        if let fv = AX.value(sys, kAXFocusedUIElementAttribute),
           let fe = AX.element(fv) {
            let items = AX.collectMenuItems(from: fe, depth: 0, maxDepth: 5)
            out += "焦点元素 \(AX.role(fe)) 条目 \(items.count)\n"
            for (_, t) in items.prefix(40) { out += "    · \(t)\n" }
        }
        return out
    }

    /// 只点开菜单看内容、不选任何条目（用于验证链路）
    func menuProbe() -> String {
        guard AXIsProcessTrusted() else { return "辅助功能未授权\n" }
        guard let item = displayMenuBarItem() else { return "找不到「屏幕镜像」图标\n" }
        var out = "图标：\(AX.label(item))\n"

        // 记录点击前已有的窗口，点击后对比找新弹出的菜单窗口
        let agent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent").first
        let agentEl = agent.map { AXUIElementCreateApplication($0.processIdentifier) }
        let beforeWindows = agentEl.map { AX.children(AX.element(AX.value($0, kAXWindowsAttribute)) ?? AXUIElementCreateSystemWide()) } ?? []

        var actions: CFArray?
        AXUIElementCopyActionNames(item, &actions)
        out += "可用动作：\(actions as? [String] ?? [])\n"
        var opened = AX.press(item)
        if !opened { opened = AXUIElementPerformAction(item, "AXShowMenu" as CFString) == .success }
        out += "打开菜单：\(opened ? "成功" : "失败")\n"
        usleep(900_000)

        let items = AX.collectMenuItems(from: item, depth: 0)
        out += "图标子菜单条目 \(items.count) 个\n"
        for (_, t) in items { out += "  · \(t)\n" }

        if let agentEl = agentEl {
            let windows = AX.children(AX.element(AX.value(agentEl, kAXWindowsAttribute)) ?? AXUIElementCreateSystemWide())
            out += "MenuBarAgent 窗口数：\(windows.count)（点击前 \(beforeWindows.count)）\n"
            for w in windows {
                out += "  窗口[\(AX.role(w))] \(AX.label(w)) 子=\(AX.children(w).count)\n"
                for sub in AX.collectMenuItems(from: w, depth: 0, maxDepth: 5).prefix(30) {
                    out += "      · \(sub.1)\n"
                }
            }
        }

        // 系统范围内当前焦点元素
        let sys = AXUIElementCreateSystemWide()
        if let fv = AX.value(sys, kAXFocusedUIElementAttribute),
           let fe = AX.element(fv) {
            out += "焦点元素：\(AX.role(fe)) \(AX.label(fe)) 子=\(AX.children(fe).count)\n"
            for sub in AX.collectMenuItems(from: fe, depth: 0, maxDepth: 5).prefix(30) {
                out += "      · \(sub.1)\n"
            }
        } else {
            out += "焦点元素读取失败 err=\(AX.lastError.rawValue)\n"
        }

        sleep(4)
        _ = AXUIElementPerformAction(item, "AXCancel" as CFString)
        _ = AX.press(item)
        return out
    }


    /// 只允许点「菜单栏那一条」：坐标必须落在某块屏幕顶部 40 点内，否则一律不点
    private func isInMenuBarBand(_ pt: CGPoint) -> Bool {
        for screen in NSScreen.screens {
            let id = DisplayUtil.displayID(of: screen)
            guard id != 0 else { continue }
            let b = CGDisplayBounds(id)
            if b.contains(pt), pt.y - b.minY <= 40 { return true }
        }
        return false
    }

    /// 兜底用的鼠标点击：位置不在菜单栏就不点，点也只点一次
    private func clickSafely(_ pt: CGPoint) -> Bool {
        guard isInMenuBarBand(pt) else {
            log("坐标 \(Int(pt.x)),\(Int(pt.y)) 不在菜单栏上，放弃点击")
            return false
        }
        clickReal(pt)
        return true
    }

    /// 打开某个菜单栏图标的菜单：先用键盘（辅助功能按下），打不开才单击一次鼠标
    @discardableResult
    func openItemMenu(_ item: AXUIElement, center: CGPoint, wait: Double = 0.55) -> Bool {
        if AX.press(item) {
            usleep(useconds_t(wait * 1_000_000))
            if menuWindow(center: center) != nil { return true }
        }
        _ = AXUIElementPerformAction(item, "AXShowMenu" as CFString)
        usleep(useconds_t(wait * 1_000_000))
        if menuWindow(center: center) != nil { return true }
        // 键盘真的打不开，才动鼠标
        guard clickSafely(center) else { return false }
        usleep(useconds_t((wait + 0.25) * 1_000_000))
        if menuWindow(center: center) != nil {
            log("键盘打不开菜单，改用一次鼠标点击")
            return true
        }
        log("鼠标点击后菜单仍未出现，停止尝试（不再重复点击）")
        return false
    }

    /// 图标中心点的屏幕坐标
    private func iconCenter(_ item: AXUIElement) -> CGPoint? {
        guard let posV = AX.value(item, kAXPositionAttribute),
              let sizeV = AX.value(item, kAXSizeAttribute),
              let pos = AX.point(posV),
              let size = AX.size(sizeV) else { return nil }
        return CGPoint(x: pos.x + size.width / 2, y: pos.y + size.height / 2)
    }

    /// 用真实点击打开「屏幕镜像」下拉菜单
    private func openMirroringMenu(_ item: AXUIElement) -> Bool {
        guard let center = iconCenter(item) else { return false }
        return openItemMenu(item, center: center, wait: 0.7)
    }

    /// 命中测试找一个菜单内的元素，再向上找到它所属的 AXWindow
    private func menuWindow(center: CGPoint) -> AXUIElement? {
        var y = center.y + 40
        while y < center.y + 300 {
            if let el = AX.element(at: CGPoint(x: center.x - 120, y: y)) {
                var node: AXUIElement? = el
                var depth = 0
                while let cur = node, depth < 8 {
                    if AX.role(cur) == "AXWindow" { return cur }
                    if let parentV = AX.value(cur, kAXParentAttribute) {
                        node = AX.element(parentV)
                    } else {
                        node = nil
                    }
                    depth += 1
                }
            }
            y += 8
        }
        return nil
    }

    /// 递归收集窗口里所有带文字的控件（macOS 26/27 的设备行是 AXCheckBox，没有标题时退回其它类型）
    private func itemsIn(_ root: AXUIElement) -> [(element: AXUIElement, title: String)] {
        var out: [(AXUIElement, String)] = []
        let roles = ["AXCheckBox", "AXButton", "AXMenuItem", "AXStaticText", "AXRadioButton"]
        func walk(_ el: AXUIElement, _ depth: Int) {
            if depth > 9 { return }
            for child in AX.children(el) {
                let title = AX.label(child)
                let role = AX.role(child)
                if !title.isEmpty, roles.contains(role) {
                    out.append((child, title))
                }
                walk(child, depth + 1)
            }
        }
        walk(root, 0)
        return out
    }

    /// 对元素执行一次 AXPress
    private func pressMenuElement(_ element: AXUIElement) -> Bool {
        if AX.press(element) { return true }
        var actions: CFArray?
        AXUIElementCopyActionNames(element, &actions)
        for name in (actions as? [String] ?? []) where name == "AXPress" {
            return AXUIElementPerformAction(element, name as CFString) == .success
        }
        return false
    }

    /// 点击元素中心（AXPress 不行时用）
    private func clickElement(_ el: AXUIElement) -> Bool {
        guard let posV = AX.value(el, kAXPositionAttribute),
              let sizeV = AX.value(el, kAXSizeAttribute),
              let pos = AX.point(posV),
              let size = AX.size(sizeV) else { return false }
        let center = CGPoint(x: pos.x + size.width / 2, y: pos.y + size.height / 2)
        clickReal(center)
        return true
    }

    /// 选中菜单里匹配关键词的条目
    private func selectInMenu(keywords: [String], logPrefix: String) -> (matched: String?, titles: [String]) {
        guard let menuItem = displayMenuBarItem() else { return (nil, []) }
        guard openMirroringMenu(menuItem) else { return (nil, []) }
        defer { /* 菜单由调用方或下一次点击收起 */ }
        guard let win = menuWindow(center: iconCenter(menuItem) ?? .zero) else {
            _ = AX.press(menuItem)
            return (nil, [])
        }
        let items = itemsIn(win)
        log("\(logPrefix)菜单条目 \(items.count) 个：\(items.map { $0.title }.joined(separator: " / "))")
        if let hit = items.first(where: { item in
            let lower = item.title.lowercased()
            return keywords.contains { lower.contains($0.lowercased()) }
        }) {
            let ok = pressMenuElement(hit.element) || clickElement(hit.element)
            if ok {
                log("\(logPrefix)点击条目：\(hit.title)")
                return (ok ? hit.title : nil, items.map { $0.title })
            }
        }
        _ = AX.press(menuItem)
        return (nil, items.map { $0.title })
    }

    /// 在系统「屏幕镜像」菜单里点一行（把 iPad 镜像到外接屏、或切回扩展屏）
    /// 只做菜单操作，不碰 CGDisplayMirrorsDisplay——那样会把随航会话弄断
    func selectRow(keywords: [String], logPrefix: String) -> (matched: String?, titles: [String]) {
        guard AXIsProcessTrusted() else { return (nil, ["没有辅助功能权限"]) }
        if displayMenuBarItem() == nil {
            // 菜单栏里没有「屏幕镜像」图标了，改从控制中心的「屏幕镜像」进
            return selectViaControlCenter(keywords: keywords, logPrefix: logPrefix)
        }
        return selectInMenu(keywords: keywords, logPrefix: logPrefix)
    }

    func connect(ipadName: String, deviceID: String? = nil,
                 settleSeconds: Double = 6.0,
                 menuFallback: Bool = true,
                 shouldAbort: (() -> Bool)? = nil) -> ConnectOutcome {
        if SystemProbe.hasIPadDisplay(matching: ipadName) { return .connected }
        // 多 iPad 先按稳定 ID 连：同名设备靠名字会连错，ID 才是唯一身份。
        if let deviceID {
            let idResult = apiConnect(deviceID: deviceID)
            if idResult.ok {
                for _ in 0..<16 {
                    if shouldAbort?() == true { return .failed("已取消") }
                    if SystemProbe.hasIPadDisplay(matching: ipadName) { return .connected }
                    Thread.sleep(forTimeInterval: 0.5)
                }
                return .connected
            }
            log("按 ID 连接失败：\(idResult.info)，回退按名字")
        }
        // 第一优先：直接调系统随航接口，不点任何菜单
        var api = apiConnectRetry(ipadName: ipadName, settleSeconds: settleSeconds, shouldAbort: shouldAbort)
        if shouldAbort?() == true { return .failed("已取消") }
        if api.ok {
            log(api.info)
            return .connected
        }
        if shouldAbort?() == true { return .failed("已取消") }
        // 「设备被占用」多半是上次异常断开留下的随航会话：先通过接口把残留会话释放掉，
        // 再结束显示代理，等系统把屏摘掉，留足缓冲后重试。
        var stillBusy = false
        if api.info.contains("already in use") && !SystemProbe.hasIPadDisplay(matching: ipadName) {
            log("接口报设备被占用，先释放残留会话并清掉随航代理再重试")
            if apiDisconnect(ipadName: ipadName) {
                log("占用清理：已通过随航接口释放残留会话")
            }
            _ = disconnectByKillingAgent()
            // 杀掉代理不等于会话立刻释放：等系统把屏摘掉，再给 3 秒缓冲，
            // 否则第二次调用常常还是「被占用」，白撞一轮（1.8.32 修）
            for _ in 0..<10 where SystemProbe.hasIPadDisplay(matching: ipadName) {
                if shouldAbort?() == true { return .failed("已取消") }
                Thread.sleep(forTimeInterval: 0.5)
            }
            usleep(3_000_000)
            api = apiConnect(ipadName: ipadName)
            if api.ok {
                log("清理残留后连接成功")
                return .connected
            }
            // 还给一次机会：两次间隔 1.5 秒，避免“秒连秒撞”
            if api.info.contains("already in use") {
                usleep(1_500_000)
                api = apiConnect(ipadName: ipadName)
                if api.ok {
                    log("清理残留后第二次重试连接成功")
                    return .connected
                }
            }
            stillBusy = api.info.contains("already in use")
        }
        // 撞到占用一律不点菜单栏屏幕镜像（避免菜单一遍遍弹、还可能把刚接好的会话点断），
        // 直接交回上层做长冷却退避；菜单兜底只留给非占用的接口失败。
        if stillBusy {
            return .busy(api.info)
        }
        if shouldAbort?() == true { return .failed("已取消") }
        // 系统说还有别的镜像/AirPlay 会话占着：先清场再试一次接口。
        // 这时若直接去点菜单栏，那个「屏幕镜像」图标通常还没出现，会白等一轮 6 秒。
        if api.info.contains("disconnect other mirroring and AirPlay sessions") {
            log("接口报有其它镜像会话占着，先清场再重试")
            _ = disconnectByKillingAgent()
            usleep(2_000_000)
            api = apiConnect(ipadName: ipadName)
            if api.ok {
                log("清场后连接成功")
                return .connected
            }
        }
        // 开机/刚登录时系统随航服务要 8~10 秒才把设备列出来。这段时间点菜单栏是白点：
        // 菜单里只有「显示器设置…」，根本没有 iPad 条目（实测 13:21 那次就是这样白耗 2 秒）。
        // 所以这里干脆不点菜单，改成连调三次接口（间隔 2/2/3 秒），成一次就直接连。
        if api.info.contains("没列出可连设备") {
            // 系统随航服务刚从 Mac 开机起来时，设备列表是逐步出现的；
            // 原来 2/2/3 秒才看一眼，常见白等 4–5 秒。改成 0.5 秒一轮，
            // 设备一出现就立刻连（最多等 8 秒，不无限拖）。
            for i in 0..<16 {
                if shouldAbort?() == true { return .failed("已取消") }
                if i == 0 { log("接口暂时没列出设备，改为 0.5 秒轮询（最多 8 秒）") }
                usleep(500_000)
                if shouldAbort?() == true { return .failed("已取消") }
                api = apiConnect(ipadName: ipadName)
                if api.ok {
                    log("第 \(i + 1) 次轮询连接成功")
                    return .connected
                }
                if SystemProbe.hasIPadDisplay(matching: ipadName) {
                    log("系统已自己把 iPad 屏挂上，不再走点击回退")
                    return .connected
                }
            }
            log("接口轮询 8 秒仍未列出设备，系统尚未就绪，交给自动重连")
            return .failed("系统随航服务尚未就绪（接口没列出可连设备）")
        }
        // 接口报错不等于真没连上：系统常常在报错的同一秒把 iPad 屏自己挂出来。
        // 这时再回退去点菜单栏那一行，会把刚接好的会话点掉（日志里的「屏挂上后又被拆掉」就是这么来的）。
        if SystemProbe.hasIPadDisplay(matching: ipadName) {
            log("系统已自己把 iPad 屏挂上，不再走点击回退")
            return .connected
        }
        // USB 一旦在启动阶段被认出来，这轮 Wi‑Fi 连接必须马上作废；
        // 不能再走去点菜单，否则会把 USB 连接排队十几秒（1.8.19 实测 21 秒）。
        if shouldAbort?() == true { return .failed("已取消") }
        // 自动重连默认不碰菜单栏：只有上层明确放行（手动点连接，或自动已连撞两轮接口）
        // 才走菜单兜底；占用这种确定态已在上面直接交回长冷却，不会到这里。
        if !menuFallback {
            return .failed(api.info)
        }
        log("接口方式没连上：\(api.info)，改用点击方式")

        // 刚替换二进制时系统可能还没把授权评估到新进程，给它几秒缓冲再判定
        if !AXIsProcessTrusted() {
            for _ in 0..<12 {
                usleep(500_000)
                if AXIsProcessTrusted() { break }
            }
        }
        guard AXIsProcessTrusted() else {
            log("等待 6 秒后仍未获得辅助功能授权，取消连接")
            return .needsPermission
        }
        if shouldAbort?() == true { return .failed("已取消") }
        guard displayMenuBarItem() != nil else {
            // 菜单栏里没有「屏幕镜像」图标：从控制中心的「屏幕镜像」进
            let cc = selectViaControlCenter(keywords: DeviceName.keywords(ipadName) + ["ipad", "随航", "sidecar"], logPrefix: "")
            if let matched = cc.matched {
                log("已选择：\(matched)（经控制中心）")
                return .connected
            }
            let ccTitles = cc.titles.joined(separator: " / ")
            return .menuNotFound("菜单栏没有「屏幕镜像」图标，控制中心里也没读到 iPad 条目\(ccTitles.isEmpty ? "" : "（\(ccTitles)）")")
        }
        if shouldAbort?() == true { return .failed("已取消") }
        let result = selectInMenu(keywords: DeviceName.keywords(ipadName) + ["ipad", "随航", "sidecar"], logPrefix: "")
        if let matched = result.matched {
            log("已选择：\(matched)")
            return .connected
        }
        let titles = result.titles.joined(separator: " / ")
        return .deviceItemNotFound("菜单里没有 iPad 条目\(titles.isEmpty ? "（菜单里没读到任何设备）" : "：\(titles)")")
    }

    /// 尽力断开随航
    func disconnect(ipadName: String) -> Bool {
        if apiDisconnect(ipadName: ipadName) {
            log("断开：已通过随航接口断开")
            return true
        }
        // 兜底点击前再确认一次：控制中心/菜单里的设备行是「开关」语义，
        // 断开状态下点它等于重新连接，宁可不点也不能点反（1.8.37 修）
        guard SystemProbe.hasIPadDisplay(matching: ipadName) else {
            log("断开：当前没有 iPad 屏，跳过点击（避免点成连接）")
            return false
        }
        guard AXIsProcessTrusted() else { return false }
        let result = displayMenuBarItem() == nil
            ? selectViaControlCenter(keywords: DeviceName.keywords(ipadName) + ["ipad"], logPrefix: "断开")
            : selectInMenu(keywords: DeviceName.keywords(ipadName) + ["ipad"], logPrefix: "断开")
        if let matched = result.matched {
            log("断开：\(matched)")
            return true
        }
        return false
    }

    /// 掉线/占用收尾：先通过随航接口释放残留会话，再结束显示代理，
    /// 避免 manager 里挂着半活会话、下一轮连接一直报「设备已被占用」。
    func releaseResidualSession(ipadName: String) {
        if apiDisconnect(ipadName: ipadName) {
            log("释放残留会话：已通过随航接口断开")
        }
        _ = disconnectByKillingAgent(confirmScreenGone: false)
    }

    /// 菜单栏点不到时的兜底断开：直接结束随航的显示代理进程，会话随即结束
    /// （实测 SIGTERM 后 4 秒内 iPad 屏消失，系统状态正常，可再次连接）
    /// confirmScreenGone=true 时最多等 4 秒，确认屏真的消失；等不到只记日志，不把调用判成失败。
    func disconnectByKillingAgent(confirmScreenGone: Bool = false) -> Bool {
        var killed = false
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.SidecarDisplayAgent") {
            if app.terminate() { killed = true }
        }
        if !killed {
            for app in NSWorkspace.shared.runningApplications {
                let exe = app.executableURL?.lastPathComponent ?? ""
                if exe.contains("SidecarDisplayAgent") {
                    if app.terminate() { killed = true }
                }
            }
        }
        if killed { log("断开：已结束随航显示代理进程（菜单栏不可用时的兜底）") }
        if killed && confirmScreenGone {
            let deadline = Date().addingTimeInterval(4)
            while Date() < deadline {
                if !SystemProbe.hasIPadDisplay(matching: Store.shared.settings.ipadName) {
                    log("断开：已确认 iPad 屏消失")
                    return true
                }
                Thread.sleep(forTimeInterval: 0.25)
            }
            log("断开：代理已结束，但 iPad 屏 4 秒内仍在，后续拓扑会再复查")
        }
        return killed
    }

    /// 探测系统菜单栏图标的真实结构（用于适配 macOS 26/27）
    func explore() -> String {
        var out = "AXTrusted: \(AXIsProcessTrusted())\n"
        let targets = NSWorkspace.shared.runningApplications.filter {
            ($0.bundleIdentifier ?? "").contains("controlcenter") || ($0.localizedName ?? "").contains("ControlCenter")
        }
        for app in targets {
            let el = AXUIElementCreateApplication(app.processIdentifier)
            out += "== \(app.localizedName ?? "?") pid=\(app.processIdentifier) bundle=\(app.bundleIdentifier ?? "-")\n"
            // 打开增强界面后再读一次
            AXUIElementSetAttributeValue(el, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            for attr in ["AXExtrasMenuBar", "AXMenuBar"] {
                if let v = AX.value(el, attr),
                   let bar = AX.element(v) {
                    let kids = AX.children(bar)
                    out += "\(attr) children=\(kids.count)\n"
                    for c in kids { out += "    [\(AX.role(c))] \(AX.label(c))\n" }
                } else {
                    out += "\(attr) = nil\n"
                }
            }
            // 直接看 app 的子元素
            let kids = AX.children(el)
            out += "AXChildren=\(kids.count)\n"
            for c in kids {
                out += "    [\(AX.role(c))] \(AX.label(c)) sub=\(AX.children(c).count)\n"
            }
        }
        // 逐个目标打印错误码，定位 AX 通道到底断在哪
        let probes: [(String, pid_t)] = [
            ("自己", getpid()),
            ("Finder", NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.processIdentifier ?? 0),
            ("控制中心", 703)
        ]
        for (name, pid) in probes where pid != 0 {
            let el = AXUIElementCreateApplication(pid)
            let role = AX.value(el, kAXRoleAttribute)
            out += "\(name) pid=\(pid) role=\(role.map { "\($0)" } ?? "nil") err=\(AX.lastError.rawValue) children=\(AX.children(el).count)\n"
        }
        // 扫描所有进程的菜单栏附加区，找出真正承载状态图标的那一个
        for app in NSWorkspace.shared.runningApplications {
            let pid = app.processIdentifier
            guard pid > 0 else { continue }
            let el = AXUIElementCreateApplication(pid)
            guard let v = AX.value(el, "AXExtrasMenuBar"),
                  let bar = AX.element(v) else { continue }
            let kids = AX.children(bar)
            guard !kids.isEmpty else { continue }
            out += "★ \(app.localizedName ?? "?") [\(app.bundleIdentifier ?? "-")] 图标数=\(kids.count)\n"
            for c in kids { out += "     [\(AX.role(c))] \(AX.label(c))\n" }
        }
        // 细看 MenuBarAgent 那 5 个图标的属性，找出「显示器」
        if let mba = NSWorkspace.shared.runningApplications.first(where: { ($0.bundleIdentifier ?? "") == "com.apple.MenuBarAgent" }) {
            let el = AXUIElementCreateApplication(mba.processIdentifier)
            if let v = AX.value(el, "AXExtrasMenuBar"),
               let bar = AX.element(v) {
                for (i, g) in AX.children(bar).enumerated() {
                    out += "— 图标#\(i) [\(AX.role(g))]\n"
                    for name in AX.attributeNames(g) {
                        if name == "AXChildren" { continue }
                        if let val = AX.value(g, name) {
                            if let sv = val as? String, !sv.isEmpty { out += "     \(name) = \(sv)\n" }
                            else if let bv = val as? Bool { out += "     \(name) = \(bv)\n" }
                        }
                    }
                    let kids = AX.children(g)
                    out += "     子元素=\(kids.count)"
                    for k in kids.prefix(4) { out += " <\(AX.role(k)):\(AX.label(k))>" }
                    out += "\n"
                }
            }
        }
        // 用无关目标验证 AX 通道是否真的通
        let sys = AXUIElementCreateSystemWide()
        if let fv = AX.value(sys, kAXFocusedApplicationAttribute),
           let fe = AX.element(fv) {
            out += "全系统读取：OK，前台=\(AX.string(fe, kAXTitleAttribute) ?? "-")，子元素=\(AX.children(fe).count)\n"
        } else {
            out += "全系统读取：失败，错误码=\(AX.lastError.rawValue)\n"
        }
        return out
    }

    /// 导出 AX 结构，便于适配不同系统版本的菜单文字
    /// macOS 26/27 起菜单栏状态图标由 MenuBarAgent 承载（ControlCenter 不再暴露 AXExtrasMenuBar），
    /// 所以两个宿主都试：先新系统，再旧系统；都没有才算真读不到。
    func axDump(ipadName: String) -> String {
        var out = "AXTrusted: \(AXIsProcessTrusted())\n"
        guard AXIsProcessTrusted() else { return out + "（未获得辅助功能权限，无法读取菜单结构）\n" }

        let hosts: [(String, String)] = [
            ("MenuBarAgent", "com.apple.MenuBarAgent"),
            ("ControlCenter", "com.apple.controlcenter")
        ]
        for (hostName, bundleID) in hosts {
            guard let host = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
                  let barValue = AX.value(AXUIElementCreateApplication(host.processIdentifier), "AXExtrasMenuBar"),
                  let bar = AX.element(barValue) else { continue }
            let icons = AX.children(bar)
            guard !icons.isEmpty else { continue }
            out += "宿主：\(hostName)（\(bundleID)），图标 \(icons.count) 个\n"
            for item in icons {
                out += "图标: \(AX.label(item))\n"
                let sub = AX.collectMenuItems(from: item, depth: 0)
                if !sub.isEmpty {
                    for (_, title) in sub { out += "    · \(title)\n" }
                }
            }
            return out
        }
        return out + "找不到菜单栏图标（MenuBarAgent / ControlCenter 都没读到 AXExtrasMenuBar）\n"
    }
}

// MARK: - 防熄屏

final class SleepGuard {
    private var assertion: IOPMAssertionID = 0
    private(set) var active = false

    func start() {
        guard !active else { return }
        let reason = "PadLink：iPad 作为显示器期间保持画面"
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypeNoDisplaySleep as CFString,
            IOPMAssertionLevel(255),   // kIOPMAssertionLevelOn
            reason as CFString,
            &assertion)
        if result == kIOReturnSuccess {
            active = true
            log("已开启防熄屏")
        } else {
            log("防熄屏开启失败：\(result)")
        }
    }

    func stop() {
        guard active else { return }
        IOPMAssertionRelease(assertion)
        active = false
        assertion = 0
        log("已关闭防熄屏")
    }
}

// MARK: - 锁屏遮罩

final class MaskView: NSView {
    var onUnlock: (() -> Void)?

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        dirtyRect.fill()

        let config = NSImage.SymbolConfiguration(pointSize: 64, weight: .regular)
        let icon = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "锁定")?
            .withSymbolConfiguration(config)
        let iconSize = icon?.size ?? .zero
        let centerX = bounds.midX
        let iconY = bounds.midY + 20
        icon?.draw(in: NSRect(x: centerX - iconSize.width / 2,
                              y: iconY,
                              width: iconSize.width,
                              height: iconSize.height))

        let title = "屏幕已锁住"
        let subtitle = "点一下或按任意键，输入 Mac 密码解锁"
        let hint = "验证框没出现就按 Esc 取消，再按一次键重试"
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 22, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let subtitleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13),
            .foregroundColor: NSColor(white: 0.62, alpha: 1)
        ]
        let hintAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor(white: 0.45, alpha: 1)
        ]
        let titleSize = title.size(withAttributes: titleAttrs)
        let subtitleSize = subtitle.size(withAttributes: subtitleAttrs)
        let hintSize = hint.size(withAttributes: hintAttrs)
        title.draw(at: NSPoint(x: centerX - titleSize.width / 2, y: iconY - 42), withAttributes: titleAttrs)
        subtitle.draw(at: NSPoint(x: centerX - subtitleSize.width / 2, y: iconY - 68), withAttributes: subtitleAttrs)
        hint.draw(at: NSPoint(x: centerX - hintSize.width / 2, y: iconY - 90), withAttributes: hintAttrs)
    }

    override func mouseDown(with event: NSEvent) {
        onUnlock?()
    }

    override func keyDown(with event: NSEvent) {
        onUnlock?()
    }

    override var acceptsFirstResponder: Bool { true }

    // 遮罩是非 key 窗口时，第一次点击会先拿去激活窗口、不送 mouseDown，
    // 表现就是「点一下没反应、点很多下才动」；这里让第一下就交给视图处理。
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// 无边框窗口默认不能成为 key window，锁屏时按键盘就收不到事件
final class MaskWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class PrivacyMask {
    private var windows: [NSWindow] = []
    private var previousApp: NSRunningApplication?
    /// 自检用：跳过系统验证，只记录“解锁请求有没有被发起”
    var probeMode = false
    private(set) var probeTriggered = false
    func probeAuthenticate() { requestUnlock() }
    private var keyGuard: Timer?
    private var globalKeyMonitor: Any?
    private var isAuthenticating = false
    /// 刚免验证解锁过，这段时间内忽略全局按键监听唤起的验证（同一次按键会来两遍）
    private var suppressUnlockUntil: Date?
    /// 当前这次系统验证的上下文与看门狗
    private var authContext: LAContext?
    private var authWatchdog: Timer?
    /// 当前验证开始的时刻：短时间连按不重复发起，超过 30 秒仍无结果才允许作废重试（1.7.19）
    private var authStartedAt = Date.distantPast
    /// 验证代次：只有超时后主动重试才作废旧验证；短时间连按沿用当前这次，
    /// 旧验证迟到的回调必须丢掉，否则它会清掉新验证的状态（1.5.43 / 1.7.19）
    private var authGeneration = 0
    private(set) var isActive = false
    /// 锁屏期间的屏幕参数监听：插拔显示器要补遮罩
    private var screenObserver: Any?
    /// 锁屏前收起的 PadLink 自有窗口（设置、说明等），解锁后再放回来
    private var hiddenAppWindows: [NSWindow] = []

    func show() {
        guard !isActive else { return }
        previousApp = NSWorkspace.shared.frontmostApplication
        // 设置/说明窗口如果本来就开着，NSApp.activate 会把它们翻到最前面，
        // 遮罩铺上之前会露出一帧白底。先收起来，解锁时再放回。
        hiddenAppWindows = NSApp.windows.filter { $0.isVisible && $0.level == .normal }
        for window in hiddenAppWindows { window.orderOut(nil) }
        if !hiddenAppWindows.isEmpty {
            log("锁屏前收起 PadLink 窗口 \(hiddenAppWindows.count) 个")
        }
        // 先把黑幕全部铺到屏幕上，再激活 App：反过来做的话，激活那一帧会先露出
        // 前台窗口（典型是白色的设置窗），看起来像锁屏前闪一下。
        for screen in NSScreen.screens {
            windows.append(makeMaskWindow(for: screen))
        }
        isActive = true
        for window in windows { window.orderFrontRegardless() }
        // App 不在前台时无边框窗口不会成为 key window，黑幕铺好后再激活并收键盘焦点
        NSApp.activate(ignoringOtherApps: true)
        for window in windows { focusMaskWindow(window) }
        log("锁屏已显示，覆盖 \(windows.count) 块屏幕")
        // 锁屏期间守住键盘焦点：切换 App、弹过验证框之后，按键依然能唤起解锁
        // 兜底：即使当前窗口没拿到键盘焦点（比如刚用触发角把自己锁上），按任意键也能唤起解锁
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, self.isActive else { return }
            if self.isAuthenticating {
                // 验证框正开着：只认 Esc（作废这次验证，退回遮罩），“验证框被挡住”时的逃生口
                if event.keyCode == 53 {
                    self.cancelAuth(reason: "用户按 Esc 取消验证")
                }
                return
            }
            if let until = self.suppressUnlockUntil, Date() < until { return }
            self.requestUnlock()
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.rebuildForScreens() }
        keyGuard = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            guard let self, self.isActive, !self.isAuthenticating else { return }
            guard NSApp.keyWindow == nil || NSApp.keyWindow?.contentView?.isKind(of: MaskView.self) == false else { return }
            self.refocusMask()
        }
    }

    /// 给一块屏造一个全黑遮罩窗口
    private func makeMaskWindow(for screen: NSScreen) -> NSWindow {
        // 注意：init 里带 screen: 时 AppKit 会把原点再加一次该屏原点，
        // 随航屏原点不为 0（如 -1149）时遮罩就会被推到屏幕外，只黑主屏。
        // 所以这里不传 screen，建完直接用全局坐标摆到位。
        let window = MaskWindow(contentRect: screen.frame,
                                styleMask: [.borderless],
                                backing: .buffered,
                                defer: false)
        window.setFrame(screen.frame, display: false)
        // 系统验证框（coreautha）在 1000 层，遮罩也放 1000 会把验证框压在下面，锁死解不开；
        // 放到 500：盖住普通窗口与菜单栏，又给验证框留出上层
        window.level = NSWindow.Level(rawValue: 500)
        window.backgroundColor = .black
        window.isOpaque = true
        // 锁屏黑幕必须“一出现就盖满”：默认的窗口淡入/阴影会让第一帧露出桌面边缘，
        // 看起来就是黑屏前闪了一下。关掉动画和阴影，避免这一帧。
        window.animationBehavior = .none
        window.hasShadow = false
        window.ignoresMouseEvents = false
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        let view = MaskView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.onUnlock = { [weak self] in self?.requestUnlock() }
        window.contentView = view
        return window
    }

    /// 黑幕已上屏后再收键盘焦点；验证框开着时只抬窗口，不抢它的焦点
    private func focusMaskWindow(_ window: NSWindow) {
        if !isAuthenticating { window.makeKey() }
        if let view = window.contentView { window.makeFirstResponder(view) }
    }

    /// 锁屏期间插/拔了显示器：给新屏补上遮罩，拆掉已消失屏的窗口，屏换了位置也按新 frame 重建。
    /// 之前只在 show() 里按当时的屏建一次，后接入的屏就整块露在外面（1.5.42 修）。
    private func rebuildForScreens() {
        guard isActive else { return }
        let screens = NSScreen.screens
        for window in windows where !screens.contains(where: { $0.frame == window.frame }) {
            window.orderOut(nil)
        }
        windows.removeAll { window in !screens.contains { $0.frame == window.frame } }
        for screen in screens where !windows.contains(where: { $0.frame == screen.frame }) {
            let window = makeMaskWindow(for: screen)
            windows.append(window)
            window.orderFrontRegardless()
            focusMaskWindow(window)
        }
        log("锁屏中屏幕变化，遮罩已覆盖 \(windows.count) 块屏幕")
    }

    func hide() {
        guard isActive else { return }
        cancelPendingAuth()
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
        isActive = false
        keyGuard?.invalidate()
        keyGuard = nil
        if let monitor = globalKeyMonitor { NSEvent.removeMonitor(monitor) }
        globalKeyMonitor = nil
        if let observer = screenObserver { NotificationCenter.default.removeObserver(observer) }
        screenObserver = nil
        log("锁屏已解除")
        if let app = previousApp, app != NSRunningApplication.current, !app.isTerminated {
            app.activate(options: [])
        }
        previousApp = nil
        if !hiddenAppWindows.isEmpty {
            // 不在解锁后自动放回：放回来再锁，收窗那一帧仍可能残留白底。
            // 设置/说明窗口下次从菜单打开即可。
            log("解锁后保持收起 PadLink 窗口 \(hiddenAppWindows.count) 个")
            hiddenAppWindows.removeAll()
        }
    }

    /// 系统验证弹窗会抢走键盘焦点，验证未通过时把焦点交回遮罩，保证还能按键重试
    private func refocusMask() {
        guard !isAuthenticating else { return }
        NSApp.activate(ignoringOtherApps: true)
        for window in windows {
            window.makeKeyAndOrderFront(nil)
            if let view = window.contentView { window.makeFirstResponder(view) }
        }
    }

    /// 作废一次还没回调的验证：验证框被别的系统授权框挡住时会一直不回调，
    /// 界面看起来就像“锁死了”，必须能主动退出这次验证。
    private func cancelAuth(reason: String) {
        log("取消解锁验证：\(reason)")
        authWatchdog?.invalidate()
        authWatchdog = nil
        authContext?.invalidate()
        authContext = nil
        isAuthenticating = false
        authStartedAt = .distantPast
        authGeneration += 1      // 这一代作废，它迟到的回调一律丢掉
        refocusMask()
    }

    private func cancelPendingAuth() {
        authWatchdog?.invalidate()
        authWatchdog = nil
        authContext?.invalidate()
        authContext = nil
        isAuthenticating = false
        authStartedAt = .distantPast
        authGeneration += 1      // 同上：作废的验证不许再改状态
    }

    /// 免验证解锁：只给「锁屏快捷键免验证」开关用，跳过系统验证直接撤遮罩
    func quickUnlock() {
        log("免验证解锁（设置开启）")
        // 同一次按键还会被下面的全局监听收到，先压掉 0.5 秒，别让它再弹一次验证框
        suppressUnlockUntil = Date().addingTimeInterval(0.5)
        hide()
    }

    /// 请求解锁：撤掉遮罩的默认入口，必须过系统验证（1.5.39 起，快捷键也不再直接解开）
    func requestUnlock() {
        if probeMode {
            probeTriggered = true
            hide()
            return
        }
        // 验证正在进行时，短时间连按不重发；系统验证框被打断反而会一直回不来。
        // 只有超过 30 秒仍无结果，才作废重试（1.7.19）。
        if isAuthenticating {
            let age = Date().timeIntervalSince(authStartedAt)
            if age < 30 {
                log("解锁验证已在进行（\(Int(age)) 秒），不重复发起")
                return
            }
            log("上一次解锁验证超过 30 秒仍无结果，作废再重试")
            cancelPendingAuth()
        }
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            // 验证不可用（没设密码等）：别把人锁在黑幕里，直接解锁并留一条日志
            log("系统验证不可用（\(error?.localizedDescription ?? "unknown")），直接解锁")
            hide()
            return
        }
        isAuthenticating = true
        authStartedAt = Date()
        authContext = context
        // 每一次验证都拿一个新代次：回调只认自己那一代，旧代次迟到的东西全部丢掉
        authGeneration += 1
        let generation = authGeneration
        // 看门狗只负责留证据：30 秒没结果就记一行，不主动撤销系统验证框；
        // 用户再按一次快捷键才会作废重试（1.7.19）
        authWatchdog?.invalidate()
        authWatchdog = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in
            guard let self, self.isAuthenticating, generation == self.authGeneration else { return }
            self.authWatchdog = nil
            log("解锁验证 30 秒未响应，保持当前验证；再按一次快捷键可重试")
        }
        context.evaluatePolicy(.deviceOwnerAuthentication,
                               localizedReason: "验证身份以解锁 PadLink") { [weak self] success, authError in
            DispatchQueue.main.async {
                guard let self, generation == self.authGeneration else { return }
                self.authWatchdog?.invalidate()
                self.authWatchdog = nil
                self.authContext = nil
                self.isAuthenticating = false
                self.authStartedAt = .distantPast
                if success {
                    self.hide()
                } else {
                    log("解锁验证失败：\(authError?.localizedDescription ?? "")")
                    NSSound.beep()
                    self.refocusMask()
                }
            }
        }
    }
}

// MARK: - 隐私触发角

final class HotCornerMonitor {
    private var timer: Timer?
    private var dwellStart: Date?
    private var lastTriggerAt = Date.distantPast
    /// 还没“离开过角落”：此时不允许判定。开机时鼠标可能本来就在角落，
    /// 触发一次锁屏后鼠标也还停在那里，若直接允许会变成锁→解锁→再锁的死循环。
    private var mustExit = false
    private(set) var corner: String = "off"

    func update(corner: String, enabled: Bool, onTrigger: @escaping () -> Void) {
        self.corner = enabled ? corner : "off"
        timer?.invalidate()
        timer = nil
        dwellStart = nil
        mustExit = (currentZone() != nil)
        guard self.corner != "off" else { return }
        // 常驻轮询：命中后不再停表，2 秒冷却后还能继续用（原来命中一次就永久失效）
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard let zone = self.currentZone() else {
                // 鼠标离开角落：清零逗留计时，并重新武装。
                // 注意这两件事都必须在「已经离开」这条分支里做——之前写在“还在角落”那边，
                // 结果离开时走的是这里，武装状态一直没复位，锁过一次就再也不锁了。
                self.mustExit = false
                self.dwellStart = nil
                return
            }
            // 启动那一刻鼠标可能本来就停在角落（刚连上屏时常见）：这时不能算“停够了”。
            // 先要求鼠标离开过一次，才重新武装，避免开机/改设置就无故锁屏。
            if self.mustExit { self.dwellStart = nil; return }
            if Date().timeIntervalSince(self.lastTriggerAt) < 2 { return }
            if let start = self.dwellStart {
                if Date().timeIntervalSince(start) >= 0.8 {
                    self.dwellStart = nil
                    self.mustExit = true
                    self.lastTriggerAt = Date()
                    log("触发角命中：\(zone)")
                    DispatchQueue.main.async { onTrigger() }
                }
            } else {
                self.dwellStart = Date()
            }
        }
    }

    /// 鼠标是否停在所选角落附近（10pt 内）
    private func currentZone() -> String? {
        let mouse = NSEvent.mouseLocation
        for screen in NSScreen.screens {
            let f = screen.frame
            let candidates: [(String, NSPoint)] = [
                ("tl", NSPoint(x: f.minX + 1, y: f.maxY - 1)),
                ("tr", NSPoint(x: f.maxX - 1, y: f.maxY - 1)),
                ("bl", NSPoint(x: f.minX + 1, y: f.minY + 1)),
                ("br", NSPoint(x: f.maxX - 1, y: f.minY + 1))
            ]
            for (name, point) in candidates where name == corner {
                if abs(mouse.x - point.x) <= 10 && abs(mouse.y - point.y) <= 10 { return name }
            }
        }
        return nil
    }
}

// MARK: - 登录项

/// 两项与本人操作相关的系统权限，集中在这里判断，避免各处各写一套
/// 打开「隐私与安全性 → 辅助功能」面板（首次引导和设置窗口共用）
func openAccessibilityPane() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
        NSWorkspace.shared.open(url)
    }
}

/// 打开「输入监控」面板：锁屏后靠它接住键盘
func openInputMonitoringPane() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
        NSWorkspace.shared.open(url)
    }
}

/// 打开「登录项与扩展」面板：开机自启要这里放行「允许在后台」
func openLoginItemsPane() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
        NSWorkspace.shared.open(url)
    }
}

/// 打开「用户与群组」面板：自动登录的账户在这里选
func openUsersGroupsPane() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.Users-Groups-Settings.extension") {
        NSWorkspace.shared.open(url)
    }
}

/// 打开「隐私与安全性」面板：FileVault 开关在这里
func openPrivacySecurityPane() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension") {
        NSWorkspace.shared.open(url)
    }
}

enum Privacy {
    /// 辅助功能：PadLink 要靠它去点系统菜单栏的「显示器」图标
    static var accessiblityTrusted: Bool { AXIsProcessTrusted() }
    /// 输入监控：锁屏时用全局键盘监听兜底，没有它也能点一下解锁
    static var inputMonitoringTrusted: Bool { CGPreflightListenEventAccess() }
    static func requestInputMonitoring() { _ = CGRequestListenEventAccess() }
}

enum LoginItem {
    static let label = "com.wsj.padlink.agent"
    private static let plistName = "\(label).plist"
    static var legacyPlistPath: String { NSHomeDirectory() + "/Library/LaunchAgents/\(label).plist" }
    /// 看门狗必须用 /bin/sh，不依赖 PadLink 本体：主程序被签名/LWCR 拦住时，
    /// 它仍然能运行并尝试把主任务补回来。
    static let watchdogLabel = "com.wsj.padlink.watchdog"
    static var watchdogPlistPath: String { NSHomeDirectory() + "/Library/LaunchAgents/\(watchdogLabel).plist" }
    static var watchdogScriptPath: String { NSHomeDirectory() + "/Library/Application Support/PadLink/watchdog.sh" }
    /// 用户到底想不想开机自启（重装、重注册都靠它恢复）
    private static let wantKey = "PadLinkWantLoginItem"
    /// 首启是否已经替用户自动登记过开机自启：只自动尝试一次，
    /// 之后用户在设置或系统里关掉，启动链路不会再偷偷开回来。
    private static let autoRegisterKey = "PadLinkAutoLoginRegisteredOnce"

    /// 走哪条通道：mainApp = 苹果官方「打开时」登录项（默认）；
    /// agent = 传统 LaunchAgent，只在官方通道注册失败时兜底。
    private enum Channel: String { case mainApp, agent }
    private static let channelKey = "PadLinkLoginChannel"

    private static var channel: Channel {
        UserDefaults.standard.string(forKey: channelKey) == Channel.agent.rawValue ? .agent : .mainApp
    }

    static var channelText: String {
        channel == .mainApp ? "系统「打开时」登录项（SMAppService.mainApp）" : "传统 LaunchAgent（兼容兜底）"
    }

    /// macOS 13 起苹果官方的「打开时」登录项：注册、状态、界面全由系统管，
    /// PadLink 不再自己写 plist，也就不会出现“写了 plist 但系统不认”的情况。
    /// 注意：这个 API 只在 App 包内的进程里有意义，裸命令行的 Bundle.main 查不到。
    static var mainAppService: SMAppService? {
        if #available(macOS 13.0, *) { return SMAppService.mainApp }
        return nil
    }

    /// 系统对这条登录项的真实态度，直接说给用户听
    static var mainAppStatusText: String {
        guard let service = mainAppService else { return "系统不支持（要 macOS 13 以上）" }
        switch service.status {
        case .enabled: return "已在系统「登录项 → 打开时」里"
        case .requiresApproval: return "已登记，等你在系统设置里确认"
        case .notRegistered: return "未登记"
        case .notFound: return "系统里还没这条登记（开一次自启就会登记上）"
        @unknown default: return "未知状态"
        }
    }

    /// 给诊断报告用：这次进程是怎么被拉起来的。
    /// 只认“传统 job 的 pid 是否等于自己”这一条硬证据；其余一律按 App 正常启动记，
    /// 因为 RunningBoard 给手动启动的进程也会建 application.* 任务，不能拿它当“开机自启”的证据。
    static var launchSourceText: String {
        if isRunningFromLegacyJob { return "传统 LaunchAgent（兼容模式）" }
        return "App 正常启动（是否开机自启看上面那条登记）"
    }

    enum State { case off, pending, disabled, on }

    /// macOS 13 起走苹果官方 SMAppService：状态直接可查，
    /// 用户把「后台 App 活动」里的开关关掉，状态会变成 .requiresApproval
    private static var service: SMAppService? {
        if #available(macOS 13.0, *) { return SMAppService.agent(plistName: plistName) }
        return nil
    }

    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: legacyPlistPath)
    }

    /// 状态查询会起 `launchctl` 子进程；菜单刷新/首次引导调用很频繁，
    /// 所以真实查询最多 30 秒一次，`refreshBTMSync()` 可强制绕过缓存。
    private static var stateCache: State?
    private static var stateCachedAt = Date.distantPast
    private static let stateCacheSeconds: TimeInterval = 30

    static var state: State {
        if let stateCache,
           Date().timeIntervalSince(stateCachedAt) < stateCacheSeconds {
            return stateCache
        }
        return refreshState()
    }

    /// 1.8.38 起默认走苹果官方「打开时」登录项：注册状态直接读系统的，
    /// 不再靠“猜 plist 在不在”。传统 LaunchAgent 只留作兜底（老系统、
    /// 官方注册失败时），两条通道互斥，避免各自拉起一个进程抢单实例锁。
    private static func computeState() -> State {
        if channel == .mainApp, let service = mainAppService {
            switch service.status {
            case .enabled: return .on
            case .requiresApproval: return .disabled
            default: break
            }
            // 系统里没这条登记：可能用户在「打开时」里删掉了，也可能从没开过。
            // 这时才看兜底的 plist，再不行就按“用户想开但没装上”报 pending。
            if FileManager.default.fileExists(atPath: legacyPlistPath) { return legacyState }
            return UserDefaults.standard.bool(forKey: wantKey) ? .pending : .off
        }
        // 兜底通道（macOS 13 以下 / 官方注册失败）
        if FileManager.default.fileExists(atPath: legacyPlistPath) { return legacyState }
        return .off
    }

    @discardableResult
    private static func refreshState() -> State {
        let current = computeState()
        stateCache = current
        stateCachedAt = Date()
        return current
    }

    private static var legacyState: State {
        guard FileManager.default.fileExists(atPath: legacyPlistPath) else { return .off }
        // 先看 disabled 表：任务还 loaded 时 launchctl print 也会成功，
        // 但 disable 已经写明“下次登录不启动”，不能因此说 on（1.8.3 修）。
        if isLaunchdDisabled() { return .disabled }
        // 只看 print 成功不够：任务可能已加载但刚退出/未启动。
        // 只有 launchd 明确报 state = running，才算真正“已随登录启动”。
        if let out = runLaunchctlOutput(["print", "gui/\(getuid())/\(label)"]),
           out.split(separator: "\n").contains(where: {
               $0.trimmingCharacters(in: .whitespaces) == "state = running"
           }) {
            return .on
        }
        // 有的机器删了 App 又重装，系统里那条旧的「登录项」注册还在，
        // 开机由它先拉起并抢到单实例锁；传统 job 随后启动只能立刻退出（exit 0），
        // 于是永远凑不出 running。系统那条任务确实在跑，就说明开机自启生效（1.8.29）。
        if systemLoginItemJobRunning { return .on }
        // plist 在、任务却不在运行：传统 LaunchAgent 下这通常不是“等系统批准”，
        // 而是任务没 bootstrap / 被 bootout / 已退出，或用户在本机把它 disabled 了。
        return .pending
    }

    /// 系统「登录项 / 后台项目」（RunningBoard 提交）那条任务当前是否在跑。
    /// 任务名形如 application.com.wsj.padlink.<uid>.<序号>，列表里有 pid 就是在跑。
    /// 不要求 pid 等于自己：`--probe` 是独立进程，照样要能看准（1.8.29）
    private static var systemLoginItemJobRunning: Bool {
        let prefix = "application.\(Bundle.main.bundleIdentifier ?? "com.wsj.padlink")."
        guard let out = runLaunchctlOutput(["list"]) else { return false }
        for line in out.split(separator: "\n") {
            let cols = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard cols.count >= 3 else { continue }
            guard cols[2].hasPrefix(prefix) else { continue }
            // 第一列是 pid，没有在跑时是 "-"
            if cols[0] != "-", Int(cols[0]) != nil { return true }
        }
        return false
    }

    /// launchctl 自己的 disabled 表：plist 存在但服务被 disable 时，状态才显示 .disabled。
    private static func isLaunchdDisabled() -> Bool {
        guard let out = runLaunchctlOutput(["print-disabled", "gui/\(getuid())/"]) else { return false }
        let needle = "\"\(label)\" => disabled"
        return out.split(separator: "\n").contains {
            $0.trimmingCharacters(in: .whitespaces) == needle
        }
    }

    /// 当前进程是不是由传统 LaunchAgent 拉起的（同一 label）。用于避免
    /// SMAppService.unregister() 把正在运行的自己一起停掉。
    private static var isRunningFromLegacyJob: Bool {
        guard let out = runLaunchctlOutput(["print", "gui/\(getuid())/\(label)"]) else { return false }
        for line in out.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("pid = ") else { continue }
            let value = text.dropFirst("pid = ".count).trimmingCharacters(in: .whitespaces)
            if let pid = Int(value), pid == getpid() { return true }
        }
        return false
    }

    private static var lastNotified: State?

    /// 状态随手可读，这里只比对变化并通知界面刷新；真实查询走 30 秒缓存
    static func refreshBTM(completion: (() -> Void)? = nil) {
        let current = state
        if lastNotified != current {
            lastNotified = current
            NotificationCenter.default.post(name: .loginItemStateChanged, object: nil)
        }
        completion?()
    }

    static func refreshBTMSync() {
        stateCache = nil
        stateCachedAt = .distantPast
        let current = refreshState()
        lastNotified = current
        jobExitCache = nil
    }

    static func set(_ enabled: Bool) -> String? {
        // 设置动作会立即改变状态，旧缓存必须作废，不能等 30 秒。
        stateCache = nil
        stateCachedAt = .distantPast
        jobExitCache = nil
        defer { DispatchQueue.main.async { NotificationCenter.default.post(name: .loginItemStateChanged, object: nil) } }

        if enabled {
            // ① 先走官方「打开时」通道：注册成功就以系统为准
            if let service = mainAppService {
                do {
                    try service.register()
                    if service.status == .enabled || service.status == .requiresApproval {
                        UserDefaults.standard.set(Channel.mainApp.rawValue, forKey: channelKey)
                        UserDefaults.standard.set(true, forKey: wantKey)
                        // 互斥：走官方通道时把传统 plist/看门狗清掉，
                        // 否则下次登录两条通道各拉起一个进程，后到的被单实例锁当场踢掉。
                        removeLegacyEntirely()
                        log("开机自启已登记到系统「登录项 → 打开时」，已清掉传统 plist 与看门狗")
                        return nil
                    }
                    log("官方登录项注册后状态是 \(mainAppStatusText)，退回传统 LaunchAgent")
                } catch {
                    log("官方登录项注册失败（\(error.localizedDescription)），退回传统 LaunchAgent")
                }
            }
            UserDefaults.standard.set(Channel.agent.rawValue, forKey: channelKey)
            return legacySet(true)
        }

        // 关闭：两条通道都要撤掉，不能只撤一半
        if let service = mainAppService, service.status == .enabled || service.status == .requiresApproval {
            try? service.unregister()
        }
        return legacySet(false)
    }

    /// 互斥收尾：把传统通道彻底清掉（plist + 看门狗）。
    /// 当前进程如果正是这条 job 拉起的，bootout 会把自己停掉，所以只删 plist，
    /// 让这次运行继续，下次登录自然改由「打开时」那条接管。
    private static func removeLegacyEntirely() {
        if !isRunningFromLegacyJob {
            _ = runLaunchctl(["bootout", "gui/\(getuid())/\(label)"])
        }
        try? FileManager.default.removeItem(atPath: legacyPlistPath)
        removeWatchdog()
    }

    /// 升级到 1.8.38：把老的登录项（传统 LaunchAgent / 旧 SMAppService.agent）
    /// 统一迁到苹果官方「打开时」通道。迁移失败就留在兜底通道，不硬切。
    static func migrateIfNeeded() {
        guard UserDefaults.standard.bool(forKey: wantKey) else { return }
        // 先注销残留的旧 SMAppService.agent，避免同一个 label 两套注册打架
        if let service, service.status == .enabled {
            if isRunningFromLegacyJob {
                log("旧 SMAppService.agent 仍注册；当前由传统登录项运行，跳过注销避免把自己停掉")
            } else {
                try? service.unregister()
                log("已注销旧 SMAppService.agent 注册")
            }
        }
        guard let mainApp = mainAppService else {
            // macOS 13 以下没有 mainApp：留在传统 LaunchAgent
            UserDefaults.standard.set(Channel.agent.rawValue, forKey: channelKey)
            if FileManager.default.fileExists(atPath: legacyPlistPath) {
                ensureLegacyLoaded()
                ensureWatchdogLoaded()
            }
            return
        }
        if mainApp.status == .enabled || mainApp.status == .requiresApproval {
            UserDefaults.standard.set(Channel.mainApp.rawValue, forKey: channelKey)
            removeLegacyEntirely()
            return
        }
        do {
            try mainApp.register()
            guard mainApp.status == .enabled || mainApp.status == .requiresApproval else {
                throw NSError(domain: "PadLink", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: mainAppStatusText])
            }
            UserDefaults.standard.set(Channel.mainApp.rawValue, forKey: channelKey)
            removeLegacyEntirely()
            log("登录项已迁到系统「打开时」，传统 plist 与看门狗已清理")
        } catch {
            log("登录项迁到「打开时」失败：\(error.localizedDescription)，继续用传统 LaunchAgent 兜底")
            UserDefaults.standard.set(Channel.agent.rawValue, forKey: channelKey)
            if FileManager.default.fileExists(atPath: legacyPlistPath) {
                ensureLegacyLoaded()
                ensureWatchdogLoaded()
            } else if let failure = legacySet(true) {
                log("兜底登录项也没装上：\(failure)")
            }
        }
    }

    /// 重装后只要用户想开，就确保登录项还在
    static func restoreIfWanted() {
        guard UserDefaults.standard.bool(forKey: wantKey) else { return }
        if channel == .mainApp, let mainApp = mainAppService {
            if mainApp.status == .enabled || mainApp.status == .requiresApproval { return }
            do { try mainApp.register() } catch {
                log("登录项恢复「打开时」失败：\(error.localizedDescription)")
            }
            return
        }
        if FileManager.default.fileExists(atPath: legacyPlistPath) {
            ensureLegacyLoaded()
            ensureWatchdogLoaded()
        } else if let failure = legacySet(true) {
            log("登录项恢复传统 LaunchAgent 失败：\(failure)")
        }
    }

    /// 首启自动登记开机自启：只尝试一次。
    /// 系统里已有登记（含等放行）、已尝试过、或用户先前明确关过，都不再自动开回。
    static func registerOnFirstLaunch() {
        if UserDefaults.standard.bool(forKey: autoRegisterKey) { return }
        UserDefaults.standard.set(true, forKey: autoRegisterKey)

        if state != .off { return }
        // wantKey 已被写过且为 false＝用户明确关过，尊重选择不再自动登记
        if UserDefaults.standard.object(forKey: wantKey) != nil,
           !UserDefaults.standard.bool(forKey: wantKey) { return }

        if let failure = set(true) {
            log("首启自动登记开机自启失败：\(failure)")
        } else {
            log("首启已自动登记开机自启到系统「登录项 → 打开时」")
        }
    }

    private static func ensureLegacyLoaded() {
        guard FileManager.default.fileExists(atPath: legacyPlistPath) else {
            _ = legacySet(true)
            return
        }
        if runLaunchctl(["print", "gui/\(getuid())/\(label)"]) != 0 {
            // 由系统「登录项」托管时，bootstrap 只会拉起第二份、被单实例锁挡下后立刻退出；
            // plist 已经写好，等下次登录自然生效，不必现在折腾（1.8.29）
            if systemLoginItemJobRunning { return }
            _ = runLaunchctl(["bootstrap", "gui/\(getuid())", legacyPlistPath])
            _ = runLaunchctl(["kickstart", "gui/\(getuid())/\(label)"])
        }
    }

    /// 独立看门狗：/bin/sh + launchd 每 60 秒检查一次主任务。
    /// 它不依赖 PadLink 二进制，所以主程序因签名/LWCR 起不来时也能尝试补回。
    private static func ensureWatchdogLoaded() {
        do {
            try writeWatchdogScript()
            try writeWatchdogPlist()
        } catch {
            log("看门狗写入失败：\(error.localizedDescription)")
            return
        }
        if runLaunchctl(["print", "gui/\(getuid())/\(watchdogLabel)"]) != 0 {
            _ = runLaunchctl(["bootstrap", "gui/\(getuid())", watchdogPlistPath])
            _ = runLaunchctl(["kickstart", "gui/\(getuid())/\(watchdogLabel)"])
        }
    }

    private static func removeWatchdog() {
        _ = runLaunchctl(["bootout", "gui/\(getuid())/\(watchdogLabel)"])
        try? FileManager.default.removeItem(atPath: watchdogPlistPath)
        try? FileManager.default.removeItem(atPath: watchdogScriptPath)
    }

    private static func writeWatchdogScript() throws {
        let dir = NSHomeDirectory() + "/Library/Application Support/PadLink"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        // 只做一件事：主任务没加载就 bootstrap；加载着但上次异常退出、当前又没跑，才 kickstart。
        // 正常从菜单退出（exit 0）不会被看门狗拉回来，尊重用户意图。
        let text = """
        #!/bin/sh
        LABEL="com.wsj.padlink.agent"
        DOMAIN="gui/$(id -u)"
        PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
        LOG="$HOME/Library/Logs/PadLink/watchdog.log"

        [ -f "$PLIST" ] || exit 0
        mkdir -p "$HOME/Library/Logs/PadLink"

        if ! /bin/launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; then
            RC=1
            for _ in 1 2 3; do
                if /bin/launchctl bootstrap "$DOMAIN" "$PLIST" >/dev/null 2>&1; then RC=0; break; fi
                sleep 1
            done
            if [ "$RC" -ne 0 ]; then
                echo "[$(date -u +%FT%TZ)] 主登录项缺失，bootstrap 失败" >> "$LOG"
                exit 0
            fi
            /bin/launchctl kickstart "$DOMAIN/$LABEL" >/dev/null 2>&1 || true
            echo "[$(date -u +%FT%TZ)] 主登录项缺失，已补回" >> "$LOG"
            exit 0
        fi

        OUT=$(/bin/launchctl print "$DOMAIN/$LABEL" 2>/dev/null)
        if printf '%s\\n' "$OUT" | /usr/bin/grep -q 'state = running'; then
            exit 0
        fi
        LAST=$(printf '%s\\n' "$OUT" | /usr/bin/awk '/last exit code = /{print $NF; exit}')
        case "$LAST" in
            ""|0|"("*) exit 0 ;;   # 查不到、正常退出、从未退出：都不强拉
        esac
        /bin/launchctl kickstart "$DOMAIN/$LABEL" >/dev/null 2>&1 || true
        echo "[$(date -u +%FT%TZ)] 主任务异常退出（$LAST），已尝试拉起" >> "$LOG"
        exit 0
        """
        try text.write(toFile: watchdogScriptPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: watchdogScriptPath)
    }

    private static func writeWatchdogPlist() throws {
        let dir = NSHomeDirectory() + "/Library/LaunchAgents"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let script = xmlEscape(watchdogScriptPath)
        let text = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key><string>\(watchdogLabel)</string>
            <key>ProgramArguments</key><array><string>/bin/sh</string><string>\(script)</string></array>
            <key>AssociatedBundleIdentifiers</key><array><string>com.wsj.padlink</string></array>
            <key>RunAtLoad</key><true/>
            <key>StartInterval</key><integer>60</integer>
            <key>ThrottleInterval</key><integer>10</integer>
            <key>LimitLoadToSessionType</key><string>Aqua</string>
            <key>ProcessType</key><string>Background</string>
            <key>Nice</key><integer>10</integer>
        </dict>
        </plist>
        """
        try text.write(toFile: watchdogPlistPath, atomically: true, encoding: .utf8)
    }

    private static func legacySet(_ enabled: Bool) -> String? {
        // 当前进程就是主任务拉起的：bootout 会立刻结束自己，界面承诺的
        // “这次运行不受影响”会变成假话。只有不是主任务时，才允许直接停 job。
        let runningFromJob = isRunningFromLegacyJob
        // 系统「登录项」已经托管时，别再 bootstrap 第二份：它会被单实例锁挡下、
        // 立刻退出，既浪费一次启动，也让状态看起来“刚起来就没了”（1.8.29）
        let runningFromSystem = systemLoginItemJobRunning
        if enabled {
            if let service, service.status != .notRegistered, !runningFromJob { try? service.unregister() }
            if !runningFromJob {
                _ = runLaunchctl(["bootout", "gui/\(getuid())/\(label)"])
            }
            do { try writeLegacyPlist() }
            catch { return "写入登录项失败：\(error.localizedDescription)" }
            // 用户明确点“开启”时，也清掉系统 disabled 表；否则任务还能跑，
            // 但下次登录仍然不会启动，状态会一直卡在 .disabled。
            _ = runLaunchctl(["enable", "gui/\(getuid())/\(label)"])
            if runningFromJob || runningFromSystem {
                log(runningFromJob
                    ? "登录项已在当前主任务中运行，跳过 bootout/bootstrap，仅写回 plist"
                    : "开机由系统「登录项」托管，跳过 bootstrap，只写好传统 plist 兜底")
            } else {
                let rc = runLaunchctl(["bootstrap", "gui/\(getuid())", legacyPlistPath])
                guard rc == 0 else { return "注册登录项失败（launchctl \(rc)）" }
                _ = runLaunchctl(["kickstart", "gui/\(getuid())/\(label)"])
            }
            ensureWatchdogLoaded()
            UserDefaults.standard.set(true, forKey: wantKey)
            return nil
        }
        // 关闭：当前由主任务运行时不要 bootout，先清 plist/看门狗/wantKey，
        // 本次进程继续；这个 job 留到正常退出或下次登录自然消失。
        if runningFromJob {
            log("关闭登录项：当前由主任务运行，保留本次进程，只清理 plist/看门狗")
        } else {
            _ = runLaunchctl(["bootout", "gui/\(getuid())/\(label)"])
        }
        try? FileManager.default.removeItem(atPath: legacyPlistPath)
        removeWatchdog()
        if let service, service.status != .notRegistered {
            if runningFromJob {
                // 同一个 label 的 SMAppService 注销也可能把当前传统 job 一起停掉；
                // 关闭自启时先保当前进程，残留留到下次非 job 启动或安装脚本处理。
                log("关闭登录项：当前由主任务运行，跳过 SMAppService 注销，避免把自己停掉")
            } else {
                try? service.unregister()
            }
        }
        // 系统「登录项」里那条注册也得一起撤，否则下次登录照样被它拉起。
        // 自签名包可能撤不掉；撤不掉就记一行，不假装已经关掉（1.8.29）
        if runningFromSystem {
            if #available(macOS 13.0, *) {
                let mainApp = SMAppService.mainApp
                if mainApp.status == .enabled { try? mainApp.unregister() }
                if mainApp.status == .enabled {
                    log("系统「登录项」仍注册着 PadLink，需在系统设置里手动关闭，否则下次登录仍会启动")
                }
            }
        }
        UserDefaults.standard.set(false, forKey: wantKey)
        return nil
    }

    private static func writeLegacyPlist() throws {
        let dir = NSHomeDirectory() + "/Library/LaunchAgents"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let exe = xmlEscape(Bundle.main.executableURL?.path ?? "/Applications/PadLink.app/Contents/MacOS/PadLink")
        let text = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key><string>\(label)</string>
            <key>ProgramArguments</key><array><string>\(exe)</string></array>
            <key>AssociatedBundleIdentifiers</key><array><string>com.wsj.padlink</string></array>
            <key>RunAtLoad</key><true/>
            <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
            <key>LimitLoadToSessionType</key><string>Aqua</string>
            <key>ProcessType</key><string>Interactive</string>
            <key>Nice</key><integer>-10</integer>
            <key>ThrottleInterval</key><integer>1</integer>
        </dict>
        </plist>
        """
        try text.write(toFile: legacyPlistPath, atomically: true, encoding: .utf8)
    }

    private static func xmlEscape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
             .replacingOccurrences(of: "<", with: "&lt;")
             .replacingOccurrences(of: ">", with: "&gt;")
    }

    @discardableResult
    private static func runLaunchctl(_ args: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run(); process.waitUntilExit(); return process.terminationStatus } catch { return -1 }
    }

    /// 带输出的 launchctl 查询：只用于读任务退出码，输出量很小
    private static func runLaunchctlOutput(_ args: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            process.waitUntilExit()
        } catch { return nil }
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
    }

    static var statusText: String {
        switch state {
        case .on:
            if let mainApp = mainAppService, mainApp.status == .enabled {
                return "已随登录启动（系统「登录项 → 打开时」）"
            }
            if isRunningFromLegacyJob {
                if let code = jobExitCode, code != 0 {
                    return "已注册，但登录项服务没有正常运行（错误码 \(code)）"
                }
                return "已随登录启动（兼容模式：传统登录项）"
            }
            return "已随登录启动"
        case .pending:
            return "已开启，但系统里没查到这条登录项（重启 PadLink 一次，或到「登录项 → 打开时」确认）"
        case .disabled:
            if let mainApp = mainAppService, mainApp.status == .requiresApproval {
                return "系统还没放行：到「登录项与扩展 → 打开时」确认 PadLink"
            }
            return "已被系统关掉（「登录项 → 打开时」里没有它，重启不会启动）"
        case .off:
            return "未设置登录启动"
        }
    }

    /// 看门狗自身状态，给 `--probe` 用；不看门狗是否“正在跑”，
    /// 因为它是 60 秒一次的周期任务，大部分时间本来就该是 exited。
    static var watchdogStatusText: String {
        let fm = FileManager.default
        guard fm.fileExists(atPath: watchdogPlistPath) else { return "未安装（看门狗 plist 不存在）" }
        guard fm.fileExists(atPath: watchdogScriptPath) else { return "脚本缺失（\(watchdogScriptPath)）" }
        guard let out = runLaunchctlOutput(["print", "gui/\(getuid())/\(watchdogLabel)"]) else {
            return "已配置，任务未加载"
        }
        if let code = lastExitCode(from: out), code != 0 {
            return "已加载，上次退出码 \(code)"
        }
        return "已加载（每 60 秒检查）"
    }

    /// launchd 任务的最后一次退出码；查不到就返回 nil（不误判成故障）
    private static var jobExitCode: Int? {
        if let cache = jobExitCache, Date().timeIntervalSince(cache.at) < 3 { return cache.code }
        var code: Int?
        if let out = runLaunchctlOutput(["print", "gui/\(getuid())/\(label)"]) {
            code = lastExitCode(from: out)
        }
        jobExitCache = (Date(), code)
        return code
    }

    /// 解析 launchctl 的 last exit code；保留负号（如 -9），不能只取数字前缀。
    private static func lastExitCode(from output: String) -> Int? {
        for line in output.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("last exit code = ") else { continue }
            let value = text.dropFirst("last exit code = ".count)
                .trimmingCharacters(in: .whitespaces)
            return Int(value)
        }
        return nil
    }
    private static var jobExitCache: (at: Date, code: Int?)?
}

extension Notification.Name {
    /// 登录项真实状态变了（含「允许在后台」被关/被打开）
    static let loginItemStateChanged = Notification.Name("PadLinkLoginItemStateChanged")
}

// MARK: - 开机自动登录（只读判断，不写系统）

/// 自动登录能不能生效，这里只负责如实读出来：
/// 1. FileVault 必须关闭；2. 系统写了 autoLoginUser；3. /etc/kcpassword 存在
/// （后两项由「用户与群组」里的 GUI 自动写入，App 不代写）
enum AutoLogin {
    static var shortUserName: String { NSUserName() }

    private static func run(_ path: String, _ args: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// 磁盘加密开着时，登录界面读不到用户卷，自动登录原理上就不成立
    static var fileVaultOn: Bool {
        run("/usr/bin/fdesetup", ["status"]).contains("FileVault is On")
    }

    static var configuredUser: String? {
        let out = run("/usr/bin/defaults",
                      ["read", "/Library/Preferences/com.apple.loginwindow", "autoLoginUser"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return out.isEmpty ? nil : out
    }

    static var hasPasswordCopy: Bool {
        FileManager.default.fileExists(atPath: "/etc/kcpassword")
    }

    static var isActive: Bool { !fileVaultOn && configuredUser != nil && hasPasswordCopy }

    /// 给设置窗口显示的一句话状态
    static var statusText: String {
        if fileVaultOn {
            return configuredUser == nil ? "未开启（FileVault 开着，要先关掉）"
                                          : "未生效（FileVault 还开着）"
        }
        guard configuredUser != nil else { return "未开启" }
        return hasPasswordCopy ? "已开启" : "只配了一半：缺少密码副本"
    }
}

// MARK: - 卸载（连根拔掉，像从没装过）

/// 设置里的「卸载 PadLink」最终都落到这里：App 本体 + 设置 + 日志 + 缓存 + 自启项 + 授权记录全删。
/// 真删交给一段 detached 的 /bin/sh —— App 得先退出，才删得掉自己正在用的那个包。
/// 自检时可用 PADLINK_UNINSTALL_HOME / PADLINK_UNINSTALL_APP 指到假目录演练，不碰真身。
enum PadLinkUninstaller {
    static var home: String {
        ProcessInfo.processInfo.environment["PADLINK_UNINSTALL_HOME"] ?? NSHomeDirectory()
    }

    static var appBundlePath: String {
        ProcessInfo.processInfo.environment["PADLINK_UNINSTALL_APP"] ?? Bundle.main.bundlePath
    }

    /// 清单按「先数据、后本体」排，每一项都得说清删的是什么，界面上照这个报数。
    static func checklist(home: String) -> [(path: String, note: String)] {
        [
            ("\(home)/Library/Application Support/PadLink", "设置、锁文件与旧备份"),
            ("\(home)/Library/Preferences/com.wsj.padlink.plist", "偏好设置"),
            ("\(home)/Library/Caches/com.wsj.padlink", "缓存"),
            ("\(home)/Library/HTTPStorages/com.wsj.padlink", "网络缓存"),
            ("\(home)/Library/Logs/PadLink", "运行日志与诊断报告"),
            ("\(home)/Library/Saved Application State/com.wsj.padlink.savedState", "窗口状态"),
            ("\(home)/Library/LaunchAgents/com.wsj.padlink.agent.plist", "旧版自启项"),
            ("\(home)/Library/LaunchAgents/com.wsj.padlink.watchdog.plist", "旧版看门狗")
        ]
    }

    static func targetsThatExist(home: String) -> [(path: String, note: String)] {
        checklist(home: home).filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 卸载脚本全文。写出来是为了「App 退出之后」还能继续干活，也能被人肉眼检查。
    static func scriptText(home: String, app: String, pid: Int32) -> String {
        let resetTCC = ProcessInfo.processInfo.environment["PADLINK_UNINSTALL_KEEP_TCC"] == "1" ? "0" : "1"
        // 只有对着真家目录跑才碰 defaults / launchctl：演练时用假家目录，别误删本机偏好
        let isRealHome = (home == NSHomeDirectory() && app == Bundle.main.bundlePath)
        var lines: [String] = []
        lines.append("#!/bin/sh")
        lines.append("# PadLink 卸载脚本（App 自动生成，跑完自己删掉）")
        lines.append("PID=\(pid)")
        lines.append("APP=\(quote(app))")
        lines.append("")
        lines.append("# 先等 App 真的退出，最多 10 秒；还不退就强制结束")
        lines.append("i=0")
        lines.append("while kill -0 \"$PID\" 2>/dev/null; do")
        lines.append("  i=$((i+1)); [ \"$i\" -ge 40 ] && { kill -9 \"$PID\" 2>/dev/null; break; }")
        lines.append("  sleep 0.25")
        lines.append("done")
        lines.append("")
        lines.append("# 旧的 LaunchAgent 先撤再删，免得 launchd 留下找不到程序的作业")
        if isRealHome {
            lines.append("launchctl bootout \"gui/$(id -u)/com.wsj.padlink.agent\" >/dev/null 2>&1")
            lines.append("launchctl bootout \"gui/$(id -u)/com.wsj.padlink.watchdog\" >/dev/null 2>&1")
            lines.append("defaults delete com.wsj.padlink >/dev/null 2>&1")
            lines.append("defaults delete com.wsj.padlink.agent >/dev/null 2>&1")
        } else {
            lines.append("# （演练：跳过 launchctl / defaults，免得动到本机）")
        }
        lines.append("")
        for item in checklist(home: home) {
            lines.append("rm -rf \(quote(item.path))")
        }
        lines.append("rm -f \(quote(home))/Library/Logs/DiagnosticReports/PadLink* >/dev/null 2>&1")
        lines.append("rm -f /tmp/padlink-*.txt /tmp/padlink-*.log >/dev/null 2>&1")
        lines.append("")
        lines.append("# 系统「辅助功能 / 输入监控」里的授权记录也清掉，否则列表里会留一条指向已删 App 的空壳")
        if resetTCC == "1" && isRealHome {
            lines.append("tccutil reset Accessibility com.wsj.padlink >/dev/null 2>&1")
            lines.append("tccutil reset ListenEvent com.wsj.padlink >/dev/null 2>&1")
            lines.append("tccutil reset PostEvent com.wsj.padlink >/dev/null 2>&1")
        } else {
            lines.append("# （本次演练跳过 tccutil，免得动到本机授权）")
        }
        lines.append("")
        lines.append("rm -rf \"$APP\"")
        lines.append("")
        lines.append("# 留一份结果给自检看：残留一行都不该有")
        lines.append("{")
        lines.append("  echo \"PadLink 卸载完成 $(date '+%Y-%m-%d %H:%M:%S')\"")
        for item in checklist(home: home) {
            lines.append("  [ -e \(quote(item.path)) ] && echo \"残留：\(item.path)\"")
        }
        lines.append("  [ -e \"$APP\" ] && echo \"残留：$APP\"")
        lines.append("} > /tmp/padlink-uninstall.txt 2>&1")
        lines.append("rm -f \"$0\"")
        return lines.joined(separator: "\n") + "\n"
    }

    /// 写脚本并脱离 App 启动它；返回是否成功拉起来（删没删干净看 /tmp/padlink-uninstall.txt）
    static func scheduleRemoval() -> Bool {
        let script = scriptText(home: home, app: appBundlePath, pid: getpid())
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("padlink-uninstall-\(getpid()).sh")
        do {
            try script.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            log("卸载脚本写不出来：\(error.localizedDescription)")
            return false
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [url.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            log("卸载脚本起不来：\(error.localizedDescription)")
            return false
        }
        return true
    }
}

// MARK: - 入口

runApp()

