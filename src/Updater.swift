import AppKit

// PadLink · Updater.swift —— 一键更新 + 旧安装残留清理
//
// 为什么单独放在这里：更新要「下载 → 校验 → 退出 → 换包 → 重启」，
// 换包那一步必须等 App 退出后才能做，所以后半段是一段 detached /bin/sh。
// 这段脚本不联网、不读配置，只认命令行传进来的暂存目录，失败会回滚旧包。

// MARK: - 版本比较

enum PadLinkVersion {
    /// 取版本号数字核心，忽略 "v" 前缀和 "-public" 等后缀。
    /// 公开版历史的 tag 用过 "1.8.54-public"，而包内只有 "1.8.54"；
    /// 严格相等会把好包误判成坏包，所以比较前先归一化。
    static func core(_ raw: String) -> String {
        var text = raw.hasPrefix("v") ? String(raw.dropFirst()) : raw
        if let dash = text.firstIndex(of: "-") {
            text = String(text[..<dash])
        }
        return text
    }

    /// 只比较数字段，兼容 "v1.8.44"、"1.8.44" 和带后缀的 tag
    static func newer(_ remote: String, than local: String) -> Bool {
        let lhs = remote.split(separator: ".").map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
        let rhs = local.split(separator: ".").map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
        for index in 0..<max(lhs.count, rhs.count) {
            let a = index < lhs.count ? lhs[index] : 0
            let b = index < rhs.count ? rhs[index] : 0
            if a != b { return a > b }
        }
        return false
    }
}

// MARK: - 更新源

struct PadLinkRelease {
    let tag: String
    let version: String
    let assetName: String?
    let downloadURL: URL?
    let notes: String?
}

enum PadLinkUpdateError: LocalizedError {
    case network(String)
    case notPublished
    case noAsset
    case badDownload(String)
    case badPackage(String)
    case notWritable(String)

    var errorDescription: String? {
        switch self {
        case .network(let text): return text
        case .notPublished: return "GitHub 上还没有发布 Release，暂时没有可下载的安装包。"
        case .noAsset: return "这个 Release 里没有 zip 安装包，请到发布页手动下载。"
        case .badDownload(let text): return "下载失败：\(text)"
        case .badPackage(let text): return "安装包校验没通过：\(text)"
        case .notWritable(let text): return text
        }
    }
}

enum PadLinkUpdater {
    /// 默认走 GitHub 最新 Release；自检/演练时可用环境变量指到本地 feed（同 GitHub release JSON 结构）
    static var feedURL: URL {
        if let raw = ProcessInfo.processInfo.environment["PADLINK_UPDATE_FEED"],
           let url = URL(string: raw) {
            return url
        }
        return URL(string: "https://api.github.com/repos/Aiviokoo/PadLink/releases/latest")!
    }

    static var isUsingOverrideFeed: Bool {
        ProcessInfo.processInfo.environment["PADLINK_UPDATE_FEED"] != nil
    }

    /// 网络请求本身不切主线程，调用方自己决定回哪个队列。
    static func check(completion: @escaping (Result<PadLinkRelease?, Error>) -> Void) {
        var request = URLRequest(url: feedURL)
        request.timeoutInterval = 12
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("PadLink-Updater", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error = error {
                completion(.failure(PadLinkUpdateError.network(error.localizedDescription)))
                return
            }
            guard let http = response as? HTTPURLResponse else {
                completion(.failure(PadLinkUpdateError.network("没有收到 HTTP 响应")))
                return
            }
            if http.statusCode == 404 {
                completion(.success(nil))
                return
            }
            guard http.statusCode == 200, let data = data else {
                completion(.failure(PadLinkUpdateError.network("GitHub 返回 HTTP \(http.statusCode)，可能是网络或 API 限流，稍后再试。")))
                return
            }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = json["tag_name"] as? String else {
                completion(.failure(PadLinkUpdateError.network("更新信息格式不对，读不到版本号。")))
                return
            }
            let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            var assetName: String?
            var downloadURL: URL?
            if let assets = json["assets"] as? [[String: Any]] {
                for asset in assets {
                    guard let name = asset["name"] as? String,
                          let raw = asset["browser_download_url"] as? String,
                          let url = URL(string: raw) else { continue }
                    if name.lowercased().hasSuffix(".zip") {
                        assetName = name
                        downloadURL = url
                        break
                    }
                }
            }
            let notes = json["body"] as? String
            completion(.success(PadLinkRelease(tag: tag, version: version,
                                               assetName: assetName, downloadURL: downloadURL,
                                               notes: notes)))
        }.resume()
    }

    /// 同步版给命令行自检用：不阻塞主线程的回调（URLSession 默认回调在后台队列）。
    static func checkSync(timeout: TimeInterval = 20) -> Result<PadLinkRelease?, Error> {
        var result: Result<PadLinkRelease?, Error> = .failure(PadLinkUpdateError.network("超时"))
        var done = false
        check { value in
            result = value
            done = true
        }
        let deadline = Date().addingTimeInterval(timeout)
        while !done, Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        return result
    }

    // MARK: 下载与校验

    /// 下载 zip、解压、校验 bundle，返回可替换的暂存 App。
    /// completion 在后台队列回调；调用方负责切主线程。
    static func downloadAndPrepare(_ release: PadLinkRelease,
                                   completion: @escaping (Result<URL, Error>) -> Void) {
        guard let url = release.downloadURL else {
            completion(.failure(PadLinkUpdateError.noAsset))
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 45
        request.setValue("PadLink-Updater", forHTTPHeaderField: "User-Agent")
        URLSession.shared.downloadTask(with: request) { temp, response, error in
            if let error = error {
                completion(.failure(PadLinkUpdateError.badDownload(error.localizedDescription)))
                return
            }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let temp = temp else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                completion(.failure(PadLinkUpdateError.badDownload("HTTP \(code)")))
                return
            }
            do {
                let staged = try prepare(zip: temp, release: release)
                completion(.success(staged))
            } catch {
                completion(.failure(error))
            }
        }.resume()
    }

    static func downloadAndPrepareSync(_ release: PadLinkRelease,
                                       timeout: TimeInterval = 60) -> Result<URL, Error> {
        var result: Result<URL, Error> = .failure(PadLinkUpdateError.badDownload("超时"))
        var done = false
        downloadAndPrepare(release) { value in
            result = value
            done = true
        }
        let deadline = Date().addingTimeInterval(timeout)
        while !done, Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        return result
    }

    private static func prepare(zip: URL, release: PadLinkRelease) throws -> URL {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("padlink-update-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let zipURL = root.appendingPathComponent("update.zip")
        try fm.copyItem(at: zip, to: zipURL)

        // 先看文件头，避免把错误页/HTML 当 zip 解压
        if let handle = try? FileHandle(forReadingFrom: zipURL) {
            let head = handle.readData(ofLength: 2)
            try? handle.close()
            if head != Data([0x50, 0x4B]) {
                throw PadLinkUpdateError.badDownload("下载到的不是 zip 文件")
            }
        }

        let unpacked = root.appendingPathComponent("unpacked", isDirectory: true)
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", zipURL.path, unpacked.path]
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else {
            throw PadLinkUpdateError.badPackage("解压失败（ditto 退出码 \(ditto.terminationStatus)）")
        }

        guard let app = findApp(in: unpacked) else {
            throw PadLinkUpdateError.badPackage("zip 里没有 PadLink.app")
        }
        let infoURL = app.appendingPathComponent("Contents/Info.plist")
        guard let info = NSDictionary(contentsOf: infoURL),
              (info["CFBundleIdentifier"] as? String) == "com.wsj.padlink",
              let bundleVersion = info["CFBundleShortVersionString"] as? String else {
            throw PadLinkUpdateError.badPackage("包内不是 PadLink，或 Info.plist 读不出来")
        }
        guard PadLinkVersion.core(bundleVersion) == PadLinkVersion.core(release.version) else {
            throw PadLinkUpdateError.badPackage("发布信息和包内版本不一致：发布 \(release.version)，包内 \(bundleVersion)")
        }

        // 签名结构必须完整；这是自签名，不校验证书链，只保证包没被改坏
        let codesign = Process()
        codesign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        codesign.arguments = ["--verify", "--strict", app.path]
        codesign.standardOutput = FileHandle.nullDevice
        codesign.standardError = FileHandle.nullDevice
        try codesign.run()
        codesign.waitUntilExit()
        guard codesign.terminationStatus == 0 else {
            throw PadLinkUpdateError.badPackage("codesign --verify 没通过")
        }

        return app
    }

    private static func findApp(in root: URL) -> URL? {
        let fm = FileManager.default
        let direct = root.appendingPathComponent("PadLink.app")
        if fm.fileExists(atPath: direct.path) { return direct }
        guard let children = try? fm.contentsOfDirectory(at: root,
                                                         includingPropertiesForKeys: [.isDirectoryKey],
                                                         options: [.skipsHiddenFiles]) else { return nil }
        for child in children {
            let nested = child.appendingPathComponent("PadLink.app")
            if fm.fileExists(atPath: nested.path) { return nested }
        }
        return nil
    }

    // MARK: 退出后换包

    static func canReplaceCurrentBundle() -> Bool {
        let path = Bundle.main.bundlePath
        if path.contains("/AppTranslocation/") { return false }
        if path.hasPrefix("/Volumes/") { return false }
        return true
    }

    /// 写脚本并脱离 App 启动；App 随后自行退出，脚本等进程消失后换包。
    static func scheduleApply(stagedApp: URL, pid: Int32 = getpid()) -> Bool {
        guard canReplaceCurrentBundle() else { return false }
        let target = Bundle.main.bundlePath
        let logPath = Log.shared.dir.appendingPathComponent("update.log").path
        let script = scriptText(staged: stagedApp.path, target: target, pid: pid, log: logPath)
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("padlink-update-\(pid).sh")
        do {
            try script.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            log("更新脚本写不出来：\(error.localizedDescription)")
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
            log("更新脚本起不来：\(error.localizedDescription)")
            return false
        }
        return true
    }

    static func scriptText(staged: String, target: String, pid: Int32, log: String) -> String {
        func q(_ s: String) -> String {
            "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        var lines: [String] = []
        lines.append("#!/bin/sh")
        lines.append("# PadLink 更新脚本（App 自动生成，跑完自删）")
        lines.append("STAGED=\(q(staged))")
        lines.append("APP=\(q(target))")
        lines.append("LOG=\(q(log))")
        lines.append("PID=\(pid)")
        lines.append("exec >>\"$LOG\" 2>&1")
        lines.append("echo \"[$(date '+%Y-%m-%d %H:%M:%S')] 开始更新：$APP\"")
        lines.append("")
        lines.append("i=0")
        lines.append("while kill -0 \"$PID\" 2>/dev/null; do")
        lines.append("  i=$((i+1)); [ \"$i\" -ge 40 ] && { kill -9 \"$PID\" 2>/dev/null; break; }")
        lines.append("  sleep 0.25")
        lines.append("done")
        lines.append("")
        lines.append("xattr -dr com.apple.quarantine \"$STAGED\" >/dev/null 2>&1")
        lines.append("NEW=\"$APP.update-new\"")
        lines.append("OLD=\"$APP.update-old\"")
        lines.append("rm -rf \"$NEW\" \"$OLD\"")
        lines.append("")
        lines.append("if ! ditto \"$STAGED\" \"$NEW\"; then")
        lines.append("  echo \"复制新包失败，保留旧版\"; rm -rf \"$NEW\"; exit 1")
        lines.append("fi")
        lines.append("if ! codesign --verify --strict \"$NEW\"; then")
        lines.append("  echo \"新包签名校验失败，保留旧版\"; rm -rf \"$NEW\"; exit 1")
        lines.append("fi")
        lines.append("")
        lines.append("mv \"$APP\" \"$OLD\" || { echo \"旧包挪不动，放弃替换\"; rm -rf \"$NEW\"; exit 1; }")
        lines.append("if mv \"$NEW\" \"$APP\"; then")
        lines.append("  rm -rf \"$OLD\"")
        lines.append("  xattr -dr com.apple.quarantine \"$APP\" >/dev/null 2>&1")
        lines.append("  echo \"更新完成，重新启动\"")
        lines.append("  open \"$APP\"")
        lines.append("else")
        lines.append("  echo \"新包就位失败，回滚旧版\"")
        lines.append("  rm -rf \"$NEW\"")
        lines.append("  mv \"$OLD\" \"$APP\"")
        lines.append("  open \"$APP\"")
        lines.append("fi")
        lines.append("")
        lines.append("echo \"PadLink 更新结果：完成 $(date '+%Y-%m-%d %H:%M:%S')\" > /tmp/padlink-update.txt")
        let root = URL(fileURLWithPath: staged).deletingLastPathComponent().deletingLastPathComponent().path
        lines.append("rm -rf \(q(staged)) \(q(root)) >/dev/null 2>&1")
        lines.append("rm -f \"$0\"")
        return lines.joined(separator: "\n") + "\n"
    }
}

// MARK: - 旧安装残留清理（DMG 拖拽安装后不需要再跑 install.sh）

enum LegacyInstallCleanup {
    /// 只清 1.8.38 以前留下的传统 LaunchAgent / watchdog，不动系统「打开时」登录项。
    /// 如果当前进程正是旧 agent 拉起来的，就只删 plist 不 bootout，避免把自己踹掉。
    static func run() {
        DispatchQueue.global(qos: .utility).async {
            let home = NSHomeDirectory()
            let fm = FileManager.default
            let labels = ["com.wsj.padlink.agent", "com.wsj.padlink.watchdog"]
            for label in labels {
                let plist = "\(home)/Library/LaunchAgents/\(label).plist"
                guard fm.fileExists(atPath: plist) else { continue }
                let jobPID = currentJobPID(label: label)
                if jobPID != nil && jobPID != getpid() {
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                    p.arguments = ["bootout", "gui/\(getuid())/\(label)"]
                    p.standardOutput = FileHandle.nullDevice
                    p.standardError = FileHandle.nullDevice
                    try? p.run()
                    p.waitUntilExit()
                }
                try? fm.removeItem(atPath: plist)
                log("清理旧版自启文件：\(label).plist")
            }
            let watchdog = "\(home)/Library/Application Support/PadLink/watchdog.sh"
            if fm.fileExists(atPath: watchdog) {
                try? fm.removeItem(atPath: watchdog)
                log("清理旧版看门狗脚本")
            }
        }
    }

    private static func currentJobPID(label: String) -> Int32? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["print", "gui/\(getuid())/\(label)"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
        } catch { return nil }
        guard p.terminationStatus == 0 else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("pid = ") {
                return Int32(trimmed.replacingOccurrences(of: "pid = ", with: ""))
            }
        }
        return nil
    }
}
