//
//  NetworkWatch.swift
//  Wi-Fi 侧的 iPad 存在性探测（Bonjour / AWDL，尽力而为，不是硬依赖）
//

import Foundation
import Network

final class BonjourBrowser {

    private var browser: NWBrowser?
    private var started = false
    private(set) var names: Set<String> = []
    var onChange: (() -> Void)?

    func start() {
        guard !started else { return }
        started = true
        let parameters = NWParameters.tcp
        // 允许点对点（AWDL），否则很多同网段的设备根本不会出现在结果里
        parameters.includePeerToPeer = true

        let browser = NWBrowser(for: .bonjour(type: "_companion-link._tcp", domain: nil), using: parameters)
        browser.stateUpdateHandler = { state in
            log("Wi-Fi 探测状态：\(state)")
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            var found = Set<String>()
            for result in results {
                found.insert(BonjourBrowser.name(of: result.endpoint))
            }
            // 只在主线程写：读的一方（hasIPad / summary）全在主线程，避免跨线程碰同一个 Set
            DispatchQueue.main.async {
                self.names = found
                self.onChange?()
            }
        }
        browser.start(queue: DispatchQueue(label: "padlink.bonjour"))
        self.browser = browser
        log("Wi-Fi 探测已启动")
    }

    func stop() {
        browser?.cancel()
        browser = nil
        names = []
        started = false
    }

    private static func name(of endpoint: NWEndpoint) -> String {
        if case let .service(name, _, _, _) = endpoint { return name }
        return endpoint.debugDescription
    }

    /// Continuity 广播里，非本机的 Apple 设备通常是 CLink-哈希；本机则会显示电脑名
    var otherAppleDevices: [String] {
        names.filter { $0.lowercased().hasPrefix("clink-") }
    }

    /// 结果里是否明确是 iPad：只认名字含 ipad 或设置里的设备名。
    /// CLink-哈希无法区分 iPad / iPhone / 另一台 Mac，不能拿来当 iPad 的证据（1.7.18 修）。
    func hasIPad(matching ipadName: String) -> Bool {
        let target = ipadName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for raw in names {
            let n = raw.lowercased()
            if n.contains("ipad") { return true }
            if !target.isEmpty && n.contains(target) && !n.hasPrefix("clink-") { return true }
        }
        return false
    }

    var summary: String {
        let others = otherAppleDevices.count
        if others > 0 {
            return "发现 \(others) 台其他 Apple 设备"
        }
        if names.isEmpty { return "未发现设备" }
        return "仅本机"
    }
}
