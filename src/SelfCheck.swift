import AppKit
import ServiceManagement

// 命令行自检入口：全是「跑完就退出」的一次性开关，跟主程序逻辑无关，
// 单独放这里，App.swift 的 runApp() 就只剩单实例保护 + 正常启动。
// 会动屏幕布局、模拟点击的仍然要带 --dev（那道闸在 runApp() 里）。

/// 认领命令行里的自检开关。命中任一个都会自己 exit；没命中就返回，继续正常启动。
func handleCommandLineSelfChecks() {
// 提示窗自检：把当前屏幕上的小窗过一遍，打印每个窗口「认不认、会不会收」，
// 只读判断 + 真按一次（用来验证 Sidecar 的「Unable to Connect」能被认出来，1.8.41）
if CommandLine.arguments.contains("--alertprobe") {
    let before = SystemAlertMute.snapshotPublic()
    var out = "窗口快照：\(before.count) 个\n"
    for (_, info) in before.sorted(by: { $0.key < $1.key }) {
        let w = Int(info.rect.width), h = Int(info.rect.height)
        guard w >= 300, w <= 640, h >= 180, h <= 520 else { continue }
        guard info.pid != Int(getpid()) else { continue }
        let owner = info.owner.isEmpty ? "未知" : info.owner
        out += "  \(owner) \(w)x\(h) 标题=\(info.name.isEmpty ? "空" : info.name) "
        out += SystemAlertMute.isIPadAlertPublic(info) ? "→ 认作 iPad 提示窗\n" : "→ 跳过\n"
    }
    let closed = SystemAlertMute.dismissNew(seconds: 3)
    out += "收掉：\(closed) 个\n"
    print(out)
    try? out.write(toFile: "/tmp/padlink-alertprobe.txt", atomically: true, encoding: .utf8)
    exit(0)
}
// 卸载清单体检：只读，不删任何东西
if CommandLine.arguments.contains("--uninstallplan") {
    let home = PadLinkUninstaller.home
    let exist = PadLinkUninstaller.targetsThatExist(home: home)
    var out = "卸载会删掉这些（home=\(home)）：\n"
    for item in exist {
        out += "  存在 \(item.path)  （\(item.note)）\n"
    }
    out += "  App：\(PadLinkUninstaller.appBundlePath)\n"
    out += "清单共 \(PadLinkUninstaller.checklist(home: home).count) 项数据 + App；现在存在的 \(exist.count) 项\n"
    print(out)
    try? out.write(toFile: "/tmp/padlink-uninstallplan.txt", atomically: true, encoding: .utf8)
    exit(0)
}
// 真跑一遍卸载脚本（演练：把 HOME / App 路径指到假目录，别动真身）
if CommandLine.arguments.contains("--uninstallnow") {
    // 对着真家目录 + 自己的包跑，等于界面上点「卸载」那条路：先撤登录项
    if PadLinkUninstaller.home == NSHomeDirectory(),
       PadLinkUninstaller.appBundlePath == Bundle.main.bundlePath {
        do {
            try SMAppService.mainApp.unregister()
            print("登录项：已撤")
        } catch {
            print("登录项：撤销失败（继续）\(error.localizedDescription)")
        }
    }
    let script = PadLinkUninstaller.scriptText(home: PadLinkUninstaller.home,
                                               app: PadLinkUninstaller.appBundlePath,
                                               pid: 1)
    let url = "/tmp/padlink-uninstall-selftest.sh"
    try? script.write(toFile: url, atomically: true, encoding: .utf8)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [url]
    try? process.run()
    process.waitUntilExit()
    print("卸载脚本退出码：\(process.terminationStatus)")
    if let text = try? String(contentsOfFile: "/tmp/padlink-uninstall.txt", encoding: .utf8) {
        print(text)
    }
    exit(process.terminationStatus == 0 ? 0 : 1)
}
// 检查更新（只查，不下载）：打印远端版本与 zip 地址，供测试与排障
if CommandLine.arguments.contains("--updatecheck") {
    let result = PadLinkUpdater.checkSync()
    switch result {
    case .failure(let error):
        print("检查更新失败：\(error.localizedDescription)")
        exit(1)
    case .success(nil):
        print("检查更新：远端没有 Release")
        exit(0)
    case .success(let release?):
        print("远端版本：\(release.tag)（\(release.version)）")
        print("安装包：\(release.assetName ?? "无 zip")")
        print("下载地址：\(release.downloadURL?.absoluteString ?? "无")")
        print("比当前新：\(PadLinkVersion.newer(release.version, than: kAppVersion) ? "是" : "否")")
        exit(0)
    }
}
// 一键更新全链路自检：查 → 下载 → 解压 → 校验 → 写替换脚本 → 退出
if CommandLine.arguments.contains("--updatenow") {
    let check = PadLinkUpdater.checkSync()
    guard case .success(let release?) = check else {
        print("更新失败：查不到可用的 Release")
        exit(1)
    }
    print("准备更新到 \(release.tag)（当前 \(kAppVersion)）")
    let prepared = PadLinkUpdater.downloadAndPrepareSync(release)
    switch prepared {
    case .failure(let error):
        print("更新失败：\(error.localizedDescription)")
        exit(1)
    case .success(let app):
        print("已校验：\(app.path)")
        guard PadLinkUpdater.scheduleApply(stagedApp: app) else {
            print("更新失败：替换脚本起不来（当前位置不能自动替换）")
            exit(1)
        }
        print("已安排替换，退出等待脚本换包")
        exit(0)
    }
}
// 导出诊断报告（不弹任何窗口）
if CommandLine.arguments.contains("--diag") {
    if let url = Diagnostics.export(controller: SidecarBridge.shared) {
        print("已导出：\(url.path)")
    } else {
        print("导出失败")
    }
    exit(0)
}
// 打开登录启动（不弹任何窗口）
if CommandLine.arguments.contains("--loginon") {
    print(LoginItem.set(true) ?? "已打开登录启动")
    exit(0)
}
// 关闭登录启动（不弹任何窗口）
if CommandLine.arguments.contains("--nologin") {
    print(LoginItem.set(false) ?? "已关闭登录启动")
    exit(0)
}
// 重装后修复注册：换过二进制后 launchd 要重新登记一遍（LWCR 才会更新）
if CommandLine.arguments.contains("--loginreload") {
    guard LoginItem.isEnabled else { print("登录启动未开启，跳过重注册"); exit(0) }
    _ = LoginItem.set(false)
    print(LoginItem.set(true) ?? "已重新注册登录启动")
    exit(0)
}
// 登录项通道试跑：默认只读（不发任何改动），加 --apply 才真去注册
// 结果同时写到 /tmp/padlink-loginprobe.txt：用 `open -a` 启动时 stdout 拿不到，
// 只能靠这个文件回读（判断 mainApp 是否被系统认，必须在“像 App 一样被拉起”的前提下）。
if CommandLine.arguments.contains("--loginprobe") {
    let apply = CommandLine.arguments.contains("--apply")
    var out = ""
    out += "通道：\(LoginItem.channelText)\n"
    out += "mainApp：\(LoginItem.mainAppStatusText)\n"
    out += "状态：\(LoginItem.statusText)\n"
    out += "本次来源：\(LoginItem.launchSourceText)\n"
    out += "传统 plist：\(FileManager.default.fileExists(atPath: LoginItem.legacyPlistPath) ? "在" : "不在")\n"
    if apply {
        out += "register：\(LoginItem.set(true) ?? "成功")\n"
        LoginItem.refreshBTMSync()
        out += "回读 mainApp：\(LoginItem.mainAppStatusText)\n"
        out += "回读状态：\(LoginItem.statusText)\n"
    }
    print(out)
    try? out.write(toFile: "/tmp/padlink-loginprobe.txt", atomically: true, encoding: .utf8)
    exit(0)
}
// 真实鼠标点击指定坐标（用于点选菜单条目）
if CommandLine.arguments.contains("--clickat"),
   let idx = CommandLine.arguments.firstIndex(of: "--clickat"),
   idx + 1 < CommandLine.arguments.count,
   let pt = SidecarBridge.shared.point(from: CommandLine.arguments[idx + 1]) {
    SidecarBridge.shared.clickReal(pt)
    print("已点击 \(Int(pt.x)),\(Int(pt.y))")
    exit(0)
}
// 真实鼠标点击状态栏图标并读取菜单
if CommandLine.arguments.contains("--clickprobe") {
    let dump = SidecarBridge.shared.clickProbe()
    let dir = NSHomeDirectory() + "/Library/Logs/PadLink"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try? dump.write(toFile: dir + "/axtest.txt", atomically: true, encoding: .utf8)
    print(dump)
    exit(0)
}
// 只点开「屏幕镜像」菜单看条目，不选择
if CommandLine.arguments.contains("--mirrorrow"),
   let idx = CommandLine.arguments.firstIndex(of: "--mirrorrow"),
   idx + 1 < CommandLine.arguments.count {
    let kw = CommandLine.arguments[idx + 1]
    let r = SidecarBridge.shared.selectRow(keywords: [kw], logPrefix: "自检")
    let titles = r.titles.joined(separator: " / ")
    print("点中：" + (r.matched ?? "没有") + "  菜单条目：" + titles)
    exit(0)
}
if CommandLine.arguments.contains("--mbdump") {
    print(SidecarBridge.shared.menuBarDump())
    exit(0)
}
if CommandLine.arguments.contains("--apidevices") {
    print("接口设备：" + SidecarBridge.shared.apiDeviceNames().joined(separator: " / "))
    exit(0)
}
if CommandLine.arguments.contains("--ipadids") {
    let devices = SidecarBridge.shared.apiDevices()
    if devices.isEmpty { print("接口设备：无") }
    for device in devices {
        print("接口设备：\(device.name) · \(device.id) · \(device.model ?? "未知型号")")
    }
    exit(0)
}
if CommandLine.arguments.contains("--apiconnect") {
    let r = SidecarBridge.shared.apiConnect(ipadName: Store.shared.settings.ipadName)
    print("接口连接：\(r.ok ? "成功" : "失败") \(r.info)")
    exit(0)
}
if CommandLine.arguments.contains("--fakealert") {
    // 自检：自己弹一个同样措辞的提示窗，2 秒后交给 SystemAlertMute，验证能不能按掉
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let alert = NSAlert()
    alert.messageText = "无法连接 “iPad”"
    alert.informativeText = "设备已断开。"
    alert.addButton(withTitle: "好")
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
        print("关掉提示窗：" + String(SystemAlertMute.dismissNew(seconds: 4)) + " 个")
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 7.0) { exit(0) }
    alert.runModal()
}
if CommandLine.arguments.contains("--alertmute") {
    // 自检：扫一遍系统弹窗并替用户按掉，打印关掉了几个
    print("关掉系统提示窗：\(SystemAlertMute.dismissNew(seconds: 8)) 个")
    exit(0)
}
if CommandLine.arguments.contains("--windump") {
    // 自检：列出所有窗口的标题，便于确认弹窗归属
    for app in NSWorkspace.shared.runningApplications {
        let pid = app.processIdentifier
        guard pid > 0 else { continue }
        let axApp = AXUIElementCreateApplication(pid)
        let wins = (AX.value(axApp, kAXWindowsAttribute) as? [AXUIElement]) ?? []
        for w in wins {
            let title = AX.string(w, kAXTitleAttribute) ?? ""
            if !title.isEmpty { print("\(app.localizedName ?? "?")(\(pid)) | \(title)") }
        }
    }
    exit(0)
}
if CommandLine.arguments.contains("--apidisconnect") {
    print("接口断开：" + (SidecarBridge.shared.apiDisconnect(ipadName: Store.shared.settings.ipadName) ? "成功" : "失败"))
    exit(0)
}
if CommandLine.arguments.contains("--ccmirror") {
    let r = SidecarBridge.shared.selectViaControlCenter(keywords: ["显示器设置", "iPad"], logPrefix: "自检")
    print("点中：" + (r.matched ?? "没有"))
    print("条目：" + r.titles.joined(separator: " / "))
    exit(0)
}
if CommandLine.arguments.contains("--ccdump") {
    print(SidecarBridge.shared.controlCenterDump())
    exit(0)
}
if CommandLine.arguments.contains("--axclick") {
    let dump = SidecarBridge.shared.menuProbe()
    let dir = NSHomeDirectory() + "/Library/Logs/PadLink"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try? dump.write(toFile: dir + "/axtest.txt", atomically: true, encoding: .utf8)
    print(dump)
    exit(0)
}
// 菜单栏结构探测
if CommandLine.arguments.contains("--axexplore") {
    let dump = SidecarBridge.shared.explore()
    let dir = NSHomeDirectory() + "/Library/Logs/PadLink"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try? dump.write(toFile: dir + "/axtest.txt", atomically: true, encoding: .utf8)
    print(dump)
    exit(0)
}
// 辅助功能链路自检：必须在 App 进程里跑（命令行直跑会被终端顶替权限身份）
if CommandLine.arguments.contains("--axtest") {
    let settings = Store.shared.settings
    let dump = SidecarBridge.shared.axDump(ipadName: settings.ipadName)
    let dir = NSHomeDirectory() + "/Library/Logs/PadLink"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try? dump.write(toFile: dir + "/axtest.txt", atomically: true, encoding: .utf8)
    print(dump)
    exit(0)
}
// Wi-Fi 探测自检：4 秒内看能看到哪些设备
// 真实跑一次自动连接（自检）
if CommandLine.arguments.contains("--connecttest") {
    let outcome = SidecarBridge.shared.connect(ipadName: Store.shared.settings.ipadName)
    print("connect 结果：\(outcome)")
    exit(0)
}
// 断开链路自检：先走菜单，失败再走底层结束随航代理
if CommandLine.arguments.contains("--disconnecttest") {
    var ok = SidecarBridge.shared.disconnect(ipadName: Store.shared.settings.ipadName)
    print("菜单断开：\(ok)")
    if !ok {
        ok = SidecarBridge.shared.disconnectByKillingAgent()
        print("兜底结束代理：\(ok)")
    }
    exit(0)
}
if CommandLine.arguments.contains("--nettest") {
    let browser = BonjourBrowser()
    browser.start()
    Thread.sleep(forTimeInterval: 4.0)
    print("Wi-Fi 设备：\(browser.summary)")
    print("是否识别为 iPad：\(browser.hasIPad(matching: "iPad"))")
    browser.stop()
    exit(0)
}
// 镜像链路自检：建虚拟屏 → 把 iPad 镜像上去 → 立刻还原
if CommandLine.arguments.contains("--apicfg") {
    var realID: CGDirectDisplayID = 0
    for screen in NSScreen.screens where !screen.localizedName.contains("Sidecar") {
        realID = DisplayUtil.displayID(of: screen)
        print("主屏：\(screen.localizedName) ID=\(realID)")
        break
    }
    _ = SidecarBridge.shared.apiDisconnect(ipadName: Store.shared.settings.ipadName)
    Thread.sleep(forTimeInterval: 4.0)
    let r = SidecarBridge.shared.apiConnectWithConfig(ipadName: Store.shared.settings.ipadName, masterDisplayID: realID)
    print("带配置连接：\(r.ok ? "成功" : "失败") \(r.info)")
    Thread.sleep(forTimeInterval: 8.0)
    let sidecarAlive = DisplayUtil.sidecarScreen() != nil
    print("iPad 屏还在？\(sidecarAlive)")
    for screen in NSScreen.screens {
        print("屏：\(screen.localizedName)#\(DisplayUtil.displayID(of: screen)) mirrorOf=\(CGDisplayMirrorsDisplay(DisplayUtil.displayID(of: screen)))")
    }
    exit(0)
}
if CommandLine.arguments.contains("--vdmirror") {
    guard let ipad = DisplayUtil.sidecarScreen() else {
        print("没有随航屏"); exit(1)
    }
    let ipadID = DisplayUtil.displayID(of: ipad)
    var realID: CGDirectDisplayID = 0
    for screen in NSScreen.screens {
        let id = DisplayUtil.displayID(of: screen)
        if id == 0 || id == ipadID { continue }
        if screen.localizedName.contains("Sidecar") { continue }
        realID = id
        print("真实屏：\(screen.localizedName) ID=\(id)")
        break
    }
    guard realID != 0 else { print("没有真实屏"); exit(1) }
    let r = cMirrorDisplay(ipadID, realID)
    print("直调镜像结果=\(r) mirrors=\(CGDisplayMirrorsDisplay(ipadID))")
    Thread.sleep(forTimeInterval: 6.0)
    print("6 秒后 iPad 屏还在？\(DisplayUtil.sidecarScreen() != nil)")
    exit(0)
}
if CommandLine.arguments.contains("--mirrortest") {
    let manager = VirtualDisplayManager()
    guard manager.create(width: 1440, height: 1080, scale: 2) else {
        print("虚拟屏创建失败"); exit(1)
    }
    guard let sidecar = DisplayUtil.sidecarScreen() else {
        print("没有检测到随航屏"); manager.destroy(); exit(1)
    }
    let ipadID = DisplayUtil.displayID(of: sidecar)
    print("iPad 屏 ID=\(ipadID) 虚拟屏 ID=\(manager.displayID)")
    let mirrored = manager.mirror(display: ipadID, onto: manager.displayID)
    print("镜像调用=\(mirrored)，当前 mirrors=\(CGDisplayMirrorsDisplay(ipadID))")
    Thread.sleep(forTimeInterval: 2.0)
    _ = manager.unmirror(display: ipadID)
    print("还原后 mirrors=\(CGDisplayMirrorsDisplay(ipadID))")
    manager.destroy()
    exit(mirrored ? 0 : 1)
}
// 虚拟显示器自检：创建 → 打印屏幕列表 → 释放
if CommandLine.arguments.contains("--vdtest") {
    // 主程序正在跑时它已经占着一块虚拟屏（镜像状态下这块屏不会出现在 NSScreen 里，
    // 按名字查不出来），再建一块同名的会被系统直接拒掉，报成「创建失败」看着像 bug。
    // 所以按「是否还有另一个 PadLink 在跑」来判定，直接跳过。
    // 命令行直跑的自检进程自己未必登记成 NSRunningApplication，所以按「除了我之外还有没有别人」判
    let others = NSRunningApplication.runningApplications(withBundleIdentifier: "com.wsj.padlink")
        .filter { $0.processIdentifier != getpid() }
    if !others.isEmpty {
        print("主程序正在运行（PID \(others[0].processIdentifier)），虚拟屏由它占用，跳过创建测试")
        exit(0)
    }
    let manager = VirtualDisplayManager()
    let ok = manager.create(width: 1440, height: 1080, scale: 2)
    print("虚拟屏创建：\(ok ? "成功" : "失败") displayID=\(manager.displayID)")
    if ok {
        Thread.sleep(forTimeInterval: 1.2)
        let list = NSScreen.screens.map { "\($0.localizedName)#\(DisplayUtil.displayID(of: $0))" }
        print("当前屏幕：\(list.joined(separator: " | "))")
        manager.destroy()
        print("已释放")
    }
    exit(ok ? 0 : 1)
}
// 命令行自检：方便在没有界面的情况下核对识别结果
if CommandLine.arguments.contains("--probe") {
    let settings = Store.shared.settings
    print("PadLink \(kAppVersion) 自检")
    let axTrusted = AXIsProcessTrusted()
    print("辅助功能权限：\(axTrusted ? "已授权" : "未授权")")
    // 这行会骗人：从终端或别的程序里跑自检时，系统按“宿主程序”判定，
    // PadLink 明明勾了也会报未授权（1.8.30 加这句，避免再被误读）
    if !axTrusted {
        print("  提示：若系统设置里 PadLink 已勾选，这行可能失真——在终端/其它程序里运行时，系统按那个程序判定权限；以 App 实际能否操作系统菜单为准")
    }
    print("登录项：\(LoginItem.statusText)")
    print("看门狗：\(LoginItem.watchdogStatusText)")
    print("屏幕：\(SystemProbe.screenNames().joined(separator: " | "))")
    print("iPad 屏在位：\(SystemProbe.hasIPadDisplay(matching: settings.ipadName))")
    print("USB 设备：\(SystemProbe.usbDevices().map { $0.name }.joined(separator: ", "))")
    print("iPad 在 USB：\(SystemProbe.hasIPadOnUSB(matching: settings.ipadName, sidecarNames: SidecarBridge.shared.apiDeviceNames()))")
    print("设置：ipadName=\(settings.ipadName) autoConnect=\(settings.autoConnect) preventSleep=\(settings.preventSleep) hotCorner=\(settings.hotCornerEnabled ? settings.hotCorner : "off")")
    print("无显示器模式：\(settings.headlessMode) 无头 MacBook 模式：\(settings.headlessMacBookMode) 虚拟屏=\(settings.virtualWidth)x\(settings.virtualHeight)")
    exit(0)
}
}
