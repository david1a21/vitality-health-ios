import Foundation
import CryptoKit
import Capacitor
import WebKit

/**
 * 元气健康 · 热更新原生插件（iOS）
 * 把新版单文件 HTML 下载到 Library/NoCloud/ionic_built_snapshots/hot-v<版本>/，
 * 通过 Capacitor 官方 serverBasePath 立即加载，无需重装 IPA；
 * 20 秒内前端未确认加载成功则自动回滚到上一版本或内置版本。
 */
@objc(HotUpdatePlugin)
public class HotUpdatePlugin: CAPPlugin {
    private let defaults = UserDefaults.standard
    private let fm = FileManager.default
    private let maxBytes = 5 * 1024 * 1024
    private let minBytes = 20000
    private let watchdogSeconds: TimeInterval = 30
    private var watchdog: DispatchWorkItem?
    private var lastSwitchLog: String = ""
    private var switchToken: Int = 0

    private func record(_ msg: String) {
        let line = "\(Int(Date().timeIntervalSince1970)) \(msg)"
        lastSwitchLog = line
        defaults.set(line, forKey: "lastSwitchLog")
        CAPLog.print("⚡️ HotUpdate: \(msg)")
    }

    private func builtinVersion() -> String {
        return (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0"
    }

    private func hotRoot() -> URL {
        let lib = fm.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        return lib.appendingPathComponent("NoCloud", isDirectory: true).appendingPathComponent("ionic_built_snapshots", isDirectory: true)
    }

    private func builtinDir() -> URL {
        if let res = Bundle.main.resourceURL {
            return res.appendingPathComponent("public", isDirectory: true)
        }
        return Bundle.main.bundleURL.appendingPathComponent("public", isDirectory: true)
    }

    private func currentBasePath() -> String {
        return KeyValueStore.standard["serverBasePath", as: String.self] ?? ""
    }

    private func isActiveHot(_ path: String) -> Bool {
        if path.isEmpty || !path.contains("/hot-v") { return false }
        return fm.fileExists(atPath: URL(fileURLWithPath: path).appendingPathComponent("index.html").path)
    }

    private func persistBase(_ path: String) {
        if path.isEmpty {
            KeyValueStore.standard["serverBasePath"] = nil as String?
        } else {
            KeyValueStore.standard["serverBasePath"] = path
        }
    }

    /// 2.7.8：放弃在 capacitor:// 同一 host 下用查询参数/原地 reload 切换文档。
    /// 把选中目录（热更新目录或内置 public）放进一个独立的本地静态站点子目录，
    /// 再用 loadFileURL(_:allowingReadAccessTo:) 加载 file:// index.html。
    /// 这是经过 Iris / 专注项目真机验证的方式：WKWebView 只负责 file 文档，
    /// Capacitor 原生桥仍在同一个 WebView 上，插件可用，网络请求走 AiBridgePlugin。
    /// 2.9.2：源页面缺失/过小/复制后大小不一致时返回 nil，由调用方回退内置版本，
    /// 绝不再生成「页面资源缺失」占位页（那会让 WebView 失去原生桥，进而白屏）。
    private func preparePage(path: String, tag: String) -> URL? {
        let src = URL(fileURLWithPath: path, isDirectory: true)
        let srcPage = src.appendingPathComponent("index.html")
        guard let attrs = try? fm.attributesOfItem(atPath: srcPage.path),
              let size = (attrs[.size] as? NSNumber)?.intValue, size >= minBytes else {
            record("\(tag): source page missing or too small at \(srcPage.path)")
            return nil
        }
        let root = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VitalityHotPage", isDirectory: true)
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        // 单文件页面，历史 slot 一律清掉：避免旧 slot 被系统清理/误删后仍被引用。
        if let list = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: []) {
            for old in list where old.lastPathComponent.hasPrefix("slot-") {
                try? fm.removeItem(at: old)
            }
        }
        let slot = root.appendingPathComponent("slot-\(safeVersion(tag))", isDirectory: true)
        try? fm.removeItem(at: slot)
        let page = slot.appendingPathComponent("index.html")
        do {
            try fm.createDirectory(at: slot, withIntermediateDirectories: true)
            try fm.copyItem(at: srcPage, to: page)
            let copied = (try? fm.attributesOfItem(atPath: page.path))?[.size] as? NSNumber
            guard copied?.intValue == size else {
                record("\(tag): copied page size mismatch")
                try? fm.removeItem(at: slot)
                return nil
            }
            return page
        } catch {
            record("\(tag): copy page failed \(error.localizedDescription)")
            try? fm.removeItem(at: slot)
            return nil
        }
    }

    private func loadPage(_ path: String, tag: String, expect: String, attempt: Int = 0, verify: Bool = true) {
        let work = {
            guard let b = self.bridge else { self.record("\(tag): bridge nil"); return }
            guard let wv = (b.viewController as? CAPBridgeViewController)?.webView ?? b.webView else {
                self.record("\(tag): webView nil"); return
            }
            guard let page = self.preparePage(path: path, tag: tag) else {
                // 源页面不可用时不再加载占位页：清掉热更新状态，直接回内置页面。
                let builtin = self.builtinDir().path
                if path != builtin {
                    self.record("\(tag): fallback to builtin")
                    self.clearHotState()
                    self.loadPage(builtin, tag: "builtin", expect: self.builtinVersion(), attempt: 0, verify: false)
                }
                return
            }
            wv.stopLoading()
            wv.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
            self.record("\(tag): file load \(page.path)")
            if verify {
                self.switchToken += 1
                self.verifyLoaded(token: self.switchToken, version: expect, path: path, tag: tag, attempt: attempt)
            }
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    /// 彻底回到内置版本：清 pending/热目录，并让 Capacitor 记录的内置路径生效。
    private func clearHotState() {
        cancelWatchdog()
        for k in ["pending", "prevPath", "prevVersion", "version", "notes"] {
            defaults.removeObject(forKey: k)
        }
        defaults.set(0.0, forKey: "installedAt")
        persistBase("")
        switchToken += 1
        defaults.set(0, forKey: "hotBootAttempts")
        deleteHotDirs(keeping: [])
        let root = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VitalityHotPage", isDirectory: true)
        try? fm.removeItem(at: root)
    }

    /// 连续冷启动仍停留在未确认的热更新版本时，判定该热更新不可用并自动回内置，
    /// 避免白屏/闪退循环把用户锁死在无法自救的状态。
    private func bootGuard() {
        let now = Date().timeIntervalSince1970
        let last = defaults.double(forKey: "hotBootAt")
        var n = defaults.integer(forKey: "hotBootAttempts")
        if now - last > 120 { n = 0 }
        n += 1
        defaults.set(now, forKey: "hotBootAt")
        defaults.set(n, forKey: "hotBootAttempts")
        let pending = defaults.string(forKey: "pending") ?? ""
        if n >= 2 && !pending.isEmpty {
            record("boot guard: \(n) launches without markOk, cleared hot \(pending)")
            clearHotState()
        }
    }

    private func verifyLoaded(token: Int, version: String, path: String, tag: String, attempt: Int) {
        let delay: TimeInterval = attempt == 0 ? 1.5 : 1.8
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, self.switchToken == token else { return }
            let pending = self.defaults.string(forKey: "pending") ?? ""
            if pending != version {
                self.record("\(tag): ready confirmed (markOk)")
                return
            }
            guard let wv = (self.bridge?.viewController as? CAPBridgeViewController)?.webView ?? self.bridge?.webView else { return }
            wv.evaluateJavaScript("(window.__vitality && window.__vitality.APP_VER) || ''") { res, err in
                DispatchQueue.main.async {
                    guard self.switchToken == token else { return }
                    let cur = (res as? String) ?? ""
                    self.record("\(tag) check#\(attempt + 1): reported=\(cur) url=\(wv.url?.absoluteString ?? "")")
                    if cur == version {
                        self.defaults.removeObject(forKey: "pending")
                        self.cancelWatchdog()
                        self.record("\(tag): APP_VER=\(cur) confirmed, pending cleared")
                        return
                    }
                    if attempt < 3 {
                        self.loadPage(path, tag: tag, expect: version, attempt: attempt + 1, verify: false)
                        self.verifyLoaded(token: token, version: version, path: path, tag: tag, attempt: attempt + 1)
                    } else {
                        self.record("\(tag): still not loaded after retries; waiting for watchdog")
                    }
                }
            }
        }
    }

    private func statusJson() -> [String: Any] {
        let path = currentBasePath()
        let active = isActiveHot(path)
        let builtin = builtinVersion()
        return [
            "ok": true,
            "active": active,
            "version": active ? (defaults.string(forKey: "version") ?? builtin) : builtin,
            "builtin": builtin,
            "notes": active ? (defaults.string(forKey: "notes") ?? "") : "",
            "installedAt": active ? defaults.double(forKey: "installedAt") : 0,
            "dir": active ? path : "",
            "build": (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "",
            "pending": defaults.string(forKey: "pending") ?? "",
            "lastSwitch": lastSwitchLog
        ]
    }

    override public func load() {
        super.load()
        lastSwitchLog = defaults.string(forKey: "lastSwitchLog") ?? ""
        bootGuard()
        // 完整 IPA 升级后的首次启动：清理旧包遗留的热更新路径/pending 标记，确保内置新版本直接生效，不被旧热缓存劫持。
        let cleanKey = "hotStateCleanedForBuild_" + builtinVersion()
        if !defaults.bool(forKey: cleanKey) {
            cancelWatchdog()
            for k in ["pending", "prevPath", "prevVersion", "version", "notes"] {
                defaults.removeObject(forKey: k)
            }
            defaults.set(0.0, forKey: "installedAt")
            persistBase("")
            defaults.set(true, forKey: cleanKey)
            deleteHotDirs(keeping: [])
            try? fm.removeItem(at: fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("VitalityHotPage", isDirectory: true))
            record("first launch of build \(builtinVersion()), hot cache cleared")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self = self else { return }
                // Capacitor 新版二进制首次启动已忽略旧 serverBasePath 并加载内置页面；仅当仍在旧热目录时才强制回内置
                if self.isActiveHot(self.currentBasePath()) {
                    self.loadPage(self.builtinDir().path, tag: "builtin", expect: self.builtinVersion(), verify: false)
                }
            }
            return
        }
        if let pending = defaults.string(forKey: "pending"), !pending.isEmpty {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                let path = self.currentBasePath()
                if self.isActiveHot(path) {
                    self.startWatchdog(version: pending)
                    self.loadPage(path, tag: pending, expect: pending, verify: true)
                } else {
                    CAPLog.print("⚡️ HotUpdate pending path missing, rollback on launch")
                    self.rollbackToPrevious()
                }
            }
        }
    }

    @objc func status(_ call: CAPPluginCall) {
        call.resolve(statusJson())
    }

    @objc func markOk(_ call: CAPPluginCall) {
        let reported = (call.getString("version") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let pending = defaults.string(forKey: "pending"), !pending.isEmpty {
            // 只接受目标新版本自己上报 markOk；旧页面重载时不得误清新版本的 pending/看门狗
            if reported == pending {
                defaults.removeObject(forKey: "pending")
                defaults.set(0, forKey: "hotBootAttempts")
                cancelWatchdog()
            } else {
                CAPLog.print("⚡️ HotUpdate ignore markOk version mismatch: reported=\(reported), pending=\(pending)")
            }
        } else {
            cancelWatchdog()
        }
        call.resolve(["ok": true, "version": reported])
    }

    private func compareVersion(_ a: String, _ b: String) -> Int {
        let pa = a.split(separator: ".").map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0.prefix(while: { $0.isNumber })) ?? 0 }
        let n = max(pa.count, pb.count)
        for i in 0..<n {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y ? 1 : -1 }
        }
        return 0
    }

    private func makeSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 25
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: cfg)
    }

    private func fetchManifest(_ urlString: String, completion: @escaping ([String: Any]) -> Void) {
        guard urlString.hasPrefix("https://") else {
            completion(["ok": false, "message": "更新地址无效"])
            return
        }
        let ts = Int(Date().timeIntervalSince1970 * 1000)
        let joined = urlString + (urlString.contains("?") ? "&" : "?") + "t=\(ts)"
        guard let url = URL(string: joined) else {
            completion(["ok": false, "message": "更新地址无效"])
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 20
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.setValue("VitalityHotUpdate/1.7 iOS", forHTTPHeaderField: "User-Agent")
        makeSession().dataTask(with: req) { data, response, error in
            if let error = error {
                completion(["ok": false, "message": "检查更新失败：\(error.localizedDescription)"])
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status < 200 || status >= 300 {
                completion(["ok": false, "message": "检查更新失败：HTTP \(status)"])
                return
            }
            guard let data = data, data.count <= 128 * 1024,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                completion(["ok": false, "message": "检查更新失败：更新清单格式不正确"])
                return
            }
            let version = (obj["version"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let htmlUrl = (obj["url"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let notes = obj["notes"] as? String ?? ""
            let sha = (obj["sha256"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let size = obj["size"] as? Int ?? 0
            if version.isEmpty || htmlUrl.isEmpty {
                completion(["ok": false, "message": "更新清单格式不正确"])
                return
            }
            if !htmlUrl.hasPrefix("https://") {
                completion(["ok": false, "message": "更新下载地址必须使用 HTTPS"])
                return
            }
            let path = self.currentBasePath()
            let active = self.isActiveHot(path)
            let builtin = self.builtinVersion()
            let local = active ? (self.defaults.string(forKey: "version") ?? builtin) : builtin
            let available = self.compareVersion(version, local) > 0
            completion([
                "ok": true,
                "version": version,
                "notes": notes,
                "url": htmlUrl,
                "sha256": sha,
                "size": size,
                "localVersion": local,
                "updateAvailable": available
            ])
        }.resume()
    }

    @objc func check(_ call: CAPPluginCall) {
        let url = call.getString("url") ?? ""
        fetchManifest(url) { result in
            DispatchQueue.main.async { call.resolve(result) }
        }
    }

    private func sha256Hex(_ data: Data) -> String {
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func safeVersion(_ version: String) -> String {
        let allowed = CharacterSet(charactersIn: "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz._-")
        return version.components(separatedBy: allowed.inverted).joined(separator: "_")
    }

    @objc func install(_ call: CAPPluginCall) {
        let htmlUrl = call.getString("url") ?? ""
        let version = (call.getString("version") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let notes = call.getString("notes") ?? ""
        let expectedSha = (call.getString("sha256") ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !htmlUrl.hasPrefix("https://") || version.isEmpty {
            call.resolve(["ok": false, "message": "更新参数无效"])
            return
        }
        let ts = Int(Date().timeIntervalSince1970 * 1000)
        let joined = htmlUrl + (htmlUrl.contains("?") ? "&" : "?") + "t=\(ts)"
        guard let url = URL(string: joined) else {
            call.resolve(["ok": false, "message": "更新地址无效"])
            return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 25
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.setValue("no-cache", forHTTPHeaderField: "Pragma")
        req.setValue("VitalityHotUpdate/1.7 iOS", forHTTPHeaderField: "User-Agent")

        makeSession().dataTask(with: req) { [weak self] data, response, error in
            guard let self = self else { return }
            func fail(_ msg: String) {
                DispatchQueue.main.async { call.resolve(["ok": false, "message": msg]) }
            }
            if let error = error {
                fail("下载更新失败：\(error.localizedDescription)")
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status < 200 || status >= 300 {
                fail("下载更新失败：HTTP \(status)")
                return
            }
            guard let data = data else {
                fail("下载更新失败：没有返回内容")
                return
            }
            if data.count > self.maxBytes {
                fail("更新包超过大小限制")
                return
            }
            if data.count < self.minBytes {
                fail("更新包内容不完整（\(data.count) 字节）")
                return
            }
            if !expectedSha.isEmpty {
                let actual = self.sha256Hex(data)
                if actual != expectedSha {
                    fail("更新包校验失败（SHA-256 不一致）")
                    return
                }
            }
            guard let html = String(data: data, encoding: .utf8),
                  html.contains("id=\"app\""), html.contains("</html>") else {
                fail("更新包不是有效的元气健康页面")
                return
            }
            let safeVer = self.safeVersion(version)
            let root = self.hotRoot()
            let target = root.appendingPathComponent("hot-v\(safeVer)", isDirectory: true)
            let dst = target.appendingPathComponent("index.html")
            do {
                try self.fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: nil)
                try self.fm.createDirectory(at: target, withIntermediateDirectories: true, attributes: nil)
                try data.write(to: dst, options: .atomic)
                // 落盘后回读校验：写入被系统中断/磁盘异常时绝不切换，避免加载残缺页面。
                let readback = (try? Data(contentsOf: dst)) ?? Data()
                if readback.count != data.count || self.sha256Hex(readback) != self.sha256Hex(data) {
                    try? self.fm.removeItem(at: target)
                    fail("更新文件写入校验失败，请重试")
                    return
                }
            } catch {
                fail("更新文件写入失败：\(error.localizedDescription)")
                return
            }

            let prevPath = self.currentBasePath()
            let prevHot = self.isActiveHot(prevPath)
            let prevVersion = self.defaults.string(forKey: "version") ?? self.builtinVersion()
            self.defaults.set(prevHot ? prevPath : "", forKey: "prevPath")
            self.defaults.set(prevHot ? prevVersion : self.builtinVersion(), forKey: "prevVersion")
            self.defaults.set(version, forKey: "version")
            self.defaults.set(notes, forKey: "notes")
            self.defaults.set(Date().timeIntervalSince1970 * 1000, forKey: "installedAt")
            self.defaults.set(version, forKey: "pending")

            DispatchQueue.main.async { [weak self] in
                guard let self = self else {
                    call.resolve(["ok": false, "message": "更新切换失败：原生模块已释放"])
                    return
                }
                self.persistBase(target.path)
                self.startWatchdog(version: version)
                // 1) 先把成功结果交回旧页面，保证 JS 能收到 resolve 并显示“正在重启”
                call.resolve(["ok": true, "version": version])
                // 2) 350ms 后停止旧加载并导航到带版本号的新地址（避免 resolve 被新页面的提交吞掉）
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    guard let self = self else { return }
                    self.cleanupOldHotDirs(keeping: [target.path, prevHot ? prevPath : ""])
                    self.loadPage(target.path, tag: version, expect: version, attempt: 0, verify: true)
                }
            }
        }.resume()
    }

    @objc func reload(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else {
                call.resolve(["ok": false])
                return
            }
            let path = self.currentBasePath()
            let active = self.isActiveHot(path)
            let targetPath = active ? path : self.builtinDir().path
            let v = active ? (self.defaults.string(forKey: "version") ?? self.builtinVersion()) : self.builtinVersion()
            self.loadPage(targetPath, tag: v, expect: v, verify: false)
            call.resolve(["ok": true])
        }
    }

    @objc func reset(_ call: CAPPluginCall) {
        call.resolve(["ok": true])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.36) { [weak self] in
            guard let self = self else { return }
            self.cancelWatchdog()
            for k in ["pending", "prevPath", "prevVersion", "version", "notes"] {
                self.defaults.removeObject(forKey: k)
            }
            self.defaults.set(0.0, forKey: "installedAt")
            self.persistBase("")
            self.switchToken += 1
            self.loadPage(self.builtinDir().path, tag: "builtin", expect: self.builtinVersion(), verify: false)
            self.deleteHotDirs(keeping: [])
        }
    }

    private func startWatchdog(version: String) {
        cancelWatchdog()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let pending = self.defaults.string(forKey: "pending") ?? ""
            guard pending == version else { return }
            // 不能用 currentBasePath 的目录名做额外拦截：setServerBasePath 若未同步更新
            // VC 内路径，会导致看门狗误判为“不是本次版本”而不回滚，界面永久停在重启中。
            CAPLog.print("⚡️ HotUpdate watchdog timeout, rollback pending version")
            self.rollbackToPrevious()
        }
        watchdog = item
        DispatchQueue.main.asyncAfter(deadline: .now() + watchdogSeconds, execute: item)
    }

    private func cancelWatchdog() {
        watchdog?.cancel()
        watchdog = nil
    }

    private func rollbackToPrevious() {
        cancelWatchdog()
        let prevPath = defaults.string(forKey: "prevPath") ?? ""
        let prevVersion = defaults.string(forKey: "prevVersion") ?? builtinVersion()
        defaults.removeObject(forKey: "pending")
        defaults.removeObject(forKey: "prevPath")
        defaults.removeObject(forKey: "prevVersion")
        switchToken += 1
        if !prevPath.isEmpty && isActiveHot(prevPath) {
            defaults.set(prevVersion, forKey: "version")
            persistBase(prevPath)
            record("watchdog rollback -> hot \(prevVersion)")
            loadPage(prevPath, tag: prevVersion, expect: prevVersion, verify: false)
        } else {
            defaults.removeObject(forKey: "version")
            defaults.removeObject(forKey: "notes")
            defaults.set(0.0, forKey: "installedAt")
            persistBase("")
            record("watchdog rollback -> builtin \(builtinVersion())")
            loadPage(builtinDir().path, tag: "builtin", expect: builtinVersion(), verify: false)
        }
        CAPLog.print("⚡️ HotUpdate rollback finished")
    }

    private func cleanupOldHotDirs(keeping: [String]) {
        deleteHotDirs(keeping: keeping)
    }

    private func deleteHotDirs(keeping: [String]) {
        let root = hotRoot()
        guard let list = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: []) else { return }
        let keep = Set(keeping.filter { !$0.isEmpty })
        for url in list {
            let name = url.lastPathComponent
            if !name.hasPrefix("hot-v") { continue }
            if keep.contains(url.path) { continue }
            try? fm.removeItem(at: url)
        }
    }
}

extension HotUpdatePlugin: CAPBridgedPlugin {
    @objc public var identifier: String { "HotUpdatePlugin" }
    @objc public var jsName: String { "HotUpdate" }
    @objc public var pluginMethods: [CAPPluginMethod] {
        [
            CAPPluginMethod(name: "status", returnType: CAPPluginReturnPromise),
            CAPPluginMethod(name: "markOk", returnType: CAPPluginReturnPromise),
            CAPPluginMethod(name: "check", returnType: CAPPluginReturnPromise),
            CAPPluginMethod(name: "install", returnType: CAPPluginReturnPromise),
            CAPPluginMethod(name: "reload", returnType: CAPPluginReturnPromise),
            CAPPluginMethod(name: "reset", returnType: CAPPluginReturnPromise)
        ]
    }
}
