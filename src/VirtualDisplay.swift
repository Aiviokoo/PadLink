//
//  VirtualDisplay.swift
//  对 VirtualDisplay.m 封装的 C 接口做 Swift 包装
//

import Foundation
import CoreGraphics
import AppKit

@_silgen_name("PadLinkVirtualDisplayCreate")
private func cVirtualDisplayCreate(_ name: UnsafePointer<CChar>?, _ width: UInt32, _ height: UInt32, _ scale: Int32) -> UnsafeMutableRawPointer?

@_silgen_name("PadLinkVirtualDisplayID")
private func cVirtualDisplayID(_ handle: UnsafeMutableRawPointer?) -> UInt32

@_silgen_name("PadLinkVirtualDisplayDestroy")
private func cVirtualDisplayDestroy(_ handle: UnsafeMutableRawPointer?)

@_silgen_name("PadLinkMirrorDisplay")
func cMirrorDisplay(_ display: UInt32, _ master: UInt32) -> Int32

@_silgen_name("PadLinkUnmirrorDisplay")
private func cUnmirrorDisplay(_ display: UInt32) -> Int32

@_silgen_name("PadLinkSetDisplayOrigin")
private func cSetDisplayOrigin(_ display: UInt32, _ x: Int32, _ y: Int32) -> Int32

/// 管理一块「看不见」的虚拟显示器：即便没有实体显示器，系统也能正常渲染随航画面
final class VirtualDisplayManager {

    private var handle: UnsafeMutableRawPointer?
    private(set) var displayID: CGDirectDisplayID = 0
    private(set) var logicalSize: CGSize = .zero

    var isActive: Bool { handle != nil }

    @discardableResult
    func create(width: Int, height: Int, scale: Int) -> Bool {
        guard !isActive else { return true }
        // 第二道防线：设置文件/旧配置可能给负数或超大值，
        // UInt32(width) 会直接 trap；这里先拒绝，调用方会回退默认尺寸。
        guard (1...8192).contains(width), (1...8192).contains(height) else {
            log("虚拟显示器尺寸非法：\(width)x\(height)，已拒绝创建")
            return false
        }
        let safeScale = min(max(scale, 1), 3)
        let name = "PadLink Virtual"
        let created: UnsafeMutableRawPointer? = name.withCString { pointer in
            cVirtualDisplayCreate(pointer, UInt32(width), UInt32(height), Int32(safeScale))
        }
        guard let created else {
            log("虚拟显示器创建失败")
            return false
        }
        handle = created
        displayID = cVirtualDisplayID(created)
        logicalSize = CGSize(width: width, height: height)
        // 离屏安置：建好就摆到可视区外的负坐标，不让幻影底屏占主屏/可见排列，主屏留给 iPad
        placeOffScreen()
        log("虚拟显示器已就绪，displayID=\(displayID)，逻辑尺寸 \(width)x\(height) @\(safeScale)x")
        return true
    }

    func destroy() {
        guard let handle else { return }
        cVirtualDisplayDestroy(handle)
        self.handle = nil
        displayID = 0
        logicalSize = .zero
        log("虚拟显示器已释放")
    }

    /// 把虚拟屏摆到指定原点；离屏安置用负坐标把它挪出可视区。
    @discardableResult
    func setOrigin(x: Int, y: Int) -> Bool {
        guard isActive else { return false }
        let code = cSetDisplayOrigin(displayID, Int32(x), Int32(y))
        if code != 0 {
            log("虚拟屏摆位失败 code=\(code)")
            return false
        }
        return true
    }

    /// 按逻辑尺寸把虚拟屏挪到主屏左侧之外、上方之外的负坐标（离屏安置）。
    func placeOffScreen() {
        guard isActive else { return }
        let w = Int(logicalSize.width) > 0 ? Int(logicalSize.width) : 1440
        setOrigin(x: -(w + 160), y: -160)
    }

    /// 把 target 显示器镜像到 master（一般 master 就是虚拟屏）
    @discardableResult
    func mirror(display target: CGDirectDisplayID, onto master: CGDirectDisplayID) -> Bool {
        let code = cMirrorDisplay(target, master)
        if code == 0 {
            log("已把 display \(target) 镜像到 \(master)")
            return true
        }
        log("镜像失败 code=\(code)")
        return false
    }

    /// 正在退出时不写「取消镜像」的日志：那时随航会话已经没了，取消镜像必然失败，属正常
    static var shuttingDown = false

    @discardableResult
    func unmirror(display target: CGDirectDisplayID) -> Bool {
        let code = cUnmirrorDisplay(target)
        if code != 0 && !Self.shuttingDown {
            log("取消镜像 display \(target) 未生效 code=\(code)（屏已不在时属正常）")
        }
        return code == 0
    }
}

// MARK: - 显示器工具

enum DisplayUtil {
    /// NSScreen 对应的 CGDirectDisplayID
    static func displayID(of screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey(rawValue: "NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    /// 找到随航那块屏：只认系统给随航屏的名字标记（Sidecar / 随航），
    /// 不再按用户配置的 iPad 名字猜，避免一块外接屏被命名成「iPad」时误判。
    static func sidecarScreen() -> NSScreen? {
        return NSScreen.screens.first { screen in
            let n = screen.localizedName.lowercased()
            return n.contains("sidecar") || n.contains("随航")
        }
    }

    /// 在线的所有显示器 ID。镜像组里的副屏会变成 inactive、且不再出现在
    /// NSScreen.screens 里；只靠 NSScreen 枚举会把它漏掉，拆镜像时拆不到。
    static func onlineDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count)
        return ids
    }
}
