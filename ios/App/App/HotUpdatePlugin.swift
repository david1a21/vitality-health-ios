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
        if let vc = bridge?.viewController as? CAPBridgeViewController {
            let p = vc.getServerBasePath()
            if !p.isEmpty { return p }
        }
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

    private func setBase(_ path: String) {
        let work = {
            if let vc = self.bridge?.viewController as? CAPBridgeViewController {
                // setServerBasePath 只更新资源目录参数，在多个 iOS/Capacitor 版本上不会主动重载 WebView，必须显式 reload
                vc.setServerBasePath(path: path)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    vc.webView?.reload()
                }
            } else {
                self.bridge?.setServerBasePath(path)
                self.bridge?.webView?.reload()
            }
        }
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    /// 某些 iOS 版本上 setServerBasePath 更新了资源目录，但首屏 load 请求可能被旧页面/竞态吞掉。
    /// 在 JS 尚未 markOk 前按间隔补几次 reload；一旦新页面启动成功，pending 会被清除。
    private func schedulePendingReload(version: String, targetPath: String, delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self else { return }
            guard self.defaults.string(forKey: "pending") == version,
                  self.isActiveHot(targetPath) else { return }
            CAPLog.print("⚡️ HotUpdate pending page not marked ready, reload again")
            self.persistBase(targetPath)
            self.setBase(targetPath)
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
            "dir": active ? path : ""
        ]
    }

    override public func load() {
        super.load()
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
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self = self else { return }
                if !self.isActiveHot(self.currentBasePath()) {
                    self.setBase(self.builtinDir().path)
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
                if !self.fm.fileExists(atPath: dst.path) || data.count < self.minBytes {
                    fail("更新文件写入失败")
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
                // 先持久化并立即切换，再让 JS 显示“正在重启”，避免 resolve 后切换定时器被页面状态卡住。
                self.persistBase(target.path)
                self.setBase(target.path)
                self.startWatchdog(version: version)
                self.schedulePendingReload(version: version, targetPath: target.path, delay: 3.5)
                self.schedulePendingReload(version: version, targetPath: target.path, delay: 8.0)
                self.cleanupOldHotDirs(keeping: [target.path, prevHot ? prevPath : ""])
                call.resolve(["ok": true, "version": version])
            }
        }.resume()
    }

    @objc func reload(_ call: CAPPluginCall) {
        let path = currentBasePath()
        DispatchQueue.main.async { [weak self] in
            guard let self = self else {
                call.resolve(["ok": false])
                return
            }
            if !path.isEmpty { self.setBase(path) }
            else if let vc = self.bridge?.viewController as? CAPBridgeViewController {
                vc.webView?.reload()
            } else {
                self.bridge?.webView?.reload()
            }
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
            self.setBase(self.builtinDir().path)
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
        if !prevPath.isEmpty && isActiveHot(prevPath) {
            defaults.set(prevVersion, forKey: "version")
            persistBase(prevPath)
            setBase(prevPath)
        } else {
            defaults.removeObject(forKey: "version")
            defaults.removeObject(forKey: "notes")
            defaults.set(0.0, forKey: "installedAt")
            persistBase("")
            setBase(builtinDir().path)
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
