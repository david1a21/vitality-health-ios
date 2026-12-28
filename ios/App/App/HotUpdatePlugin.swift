import Foundation
import CryptoKit
import Capacitor
import WebKit

/**
 * 元气健康 · 热更新原生插件（iOS）
 *
 * 2.9.3 起改用 Capacitor 官方快照机制，不再使用 file:// 槽位：
 * 1. 新版单文件 HTML 下载校验后写入 Library/NoCloud/ionic_built_snapshots/hot-v<版本>/index.html；
 * 2. 目录写入 KeyValueStore 的 serverBasePath，并调用 CAPBridgeViewController.setServerBasePath(path:)，
 *    由 Capacitor 自己更新资源路径并重载 capacitor://localhost（原生桥始终有效，markOk 必定能回来）；
 * 3. 冷启动时 Capacitor 的 instanceDescriptor() 直接按 serverBasePath 打开快照；
 * 4. 安装新 IPA（二进制版本变化）时 Capacitor 自动清空 serverBasePath，回到内置页面；
 * 5. 切换后 20 秒内没有收到对应版本的 markOk 就自动回滚；连续两次冷启动仍未确认也自动回滚。
 */
@objc(HotUpdatePlugin)
public class HotUpdatePlugin: CAPPlugin {

    private let defaults = UserDefaults.standard
    private let fm = FileManager.default
    private let maxBytes = 5 * 1024 * 1024
    private let minBytes = 20000
    private let watchdogSeconds: TimeInterval = 20
    private var watchdog: DispatchWorkItem?
    private var lastSwitchLog: String = ""

    // MARK: - 基础工具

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
        return lib.appendingPathComponent("NoCloud", isDirectory: true)
            .appendingPathComponent("ionic_built_snapshots", isDirectory: true)
    }

    private func builtinDir() -> URL {
        if let res = Bundle.main.resourceURL {
            return res.appendingPathComponent("public", isDirectory: true)
        }
        return Bundle.main.bundleURL.appendingPathComponent("public", isDirectory: true)
    }

    private func persistedPath() -> String {
        return KeyValueStore.standard["serverBasePath", as: String.self] ?? ""
    }

    private func persistBase(_ path: String) {
        if path.isEmpty {
            KeyValueStore.standard["serverBasePath"] = nil as String?
        } else {
            KeyValueStore.standard["serverBasePath"] = path
        }
    }

    /// 目录里是否有可用页面（存在且大小合理），避免把空目录或半截文件交给 WebView。
    private func pageSize(at dir: String) -> Int {
        let page = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent("index.html")
        guard let attrs = try? fm.attributesOfItem(atPath: page.path),
              let size = (attrs[.size] as? NSNumber)?.intValue else { return 0 }
        return size
    }

    private func isValidHot(_ path: String) -> Bool {
        if path.isEmpty || !path.contains("/hot-v") { return false }
        return pageSize(at: path) >= minBytes
    }

    private func activeVersion() -> String {
        if isValidHot(persistedPath()) { return defaults.string(forKey: "version") ?? builtinVersion() }
        return builtinVersion()
    }

    private func bridgeVC() -> CAPBridgeViewController? {
        return bridge?.viewController as? CAPBridgeViewController
    }

    /// 让 Capacitor 换到指定目录并重载 capacitor://localhost。
    private func applyBase(_ path: String) {
        persistBase(path)
        guard let vc = bridgeVC() else {
            record("applyBase: bridge VC nil, only persisted \(path)")
            return
        }
        vc.setServerBasePath(path: path)
        record("applyBase -> \(path)")
    }

    private func applyBuiltin() {
        persistBase("")
        guard let vc = bridgeVC() else { return }
        vc.setServerBasePath(path: builtinDir().path)
        record("applyBase -> builtin \(builtinVersion())")
    }

    // MARK: - 生命周期

    override public func load() {
        super.load()
        lastSwitchLog = defaults.string(forKey: "lastSwitchLog") ?? ""
        let builtin = builtinVersion()

        // 完整 IPA 升级后的首次启动：Capacitor 的 instanceDescriptor 已忽略旧 serverBasePath，
        // 这里只清干净遗留标记与快照目录，避免旧热更新劫持新包。
        let cleanKey = "hotStateCleanedForBuild_" + builtin
        if !defaults.bool(forKey: cleanKey) {
            cancelWatchdog()
            for k in ["pending", "prevPath", "prevVersion", "version", "notes"] {
                defaults.removeObject(forKey: k)
            }
            defaults.set(0.0, forKey: "installedAt")
            defaults.set(0, forKey: "hotBootAttempts")
            persistBase("")
            deleteHotDirs(keeping: [])
            defaults.set(true, forKey: cleanKey)
            record("first launch of build \(builtin), hot cache cleared")
            return
        }

        let path = persistedPath()
        let runningHot = isValidHot(path)

        // 启动保护：上一次运行确实存在过（≥6 秒）却始终没有 markOk，说明热更新页面打不开。
        let now = Date().timeIntervalSince1970
        let lastBoot = defaults.double(forKey: "hotBootAt")
        var attempts = defaults.integer(forKey: "hotBootAttempts")
        if runningHot && lastBoot > 0 {
            if now - lastBoot >= 6 {
                attempts += 1
            }
        } else if !runningHot {
            attempts = 0
        }
        defaults.set(now, forKey: "hotBootAt")
        defaults.set(attempts, forKey: "hotBootAttempts")
        if runningHot && attempts >= 2 {
            record("boot guard: \(attempts) cold launches of \(path) without markOk, rollback")
            rollbackToBuiltin(deleteFailed: true)
            return
        }

        let pending = defaults.string(forKey: "pending") ?? ""
        guard runningHot else {
            if !pending.isEmpty {
                record("pending \(pending) but no valid snapshot, rollback to builtin")
                rollbackToBuiltin(deleteFailed: true)
            }
            return
        }
        if !pending.isEmpty {
            // 刚切换过：Capacitor 冷启动已按 serverBasePath 打开该快照，这里补看门狗确认。
            startWatchdog(version: pending, path: path)
        }
    }

    // MARK: - 状态

    @objc func status(_ call: CAPPluginCall) {
        let path = persistedPath()
        let active = isValidHot(path)
        let builtin = builtinVersion()
        call.resolve([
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
        ])
    }

    @objc func markOk(_ call: CAPPluginCall) {
        let reported = (call.getString("version") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(0, forKey: "hotBootAttempts")
        if let pending = defaults.string(forKey: "pending"), !pending.isEmpty {
            // 只接受目标新版本自己上报；旧页面重载时不得误清新版本的看门狗。
            if reported == pending {
                defaults.removeObject(forKey: "pending")
                cancelWatchdog()
                record("markOk confirmed \(reported)")
            } else {
                record("markOk ignored: reported=\(reported) pending=\(pending)")
            }
        } else {
            cancelWatchdog()
        }
        call.resolve(["ok": true, "version": reported])
    }

    // MARK: - 版本比较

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

    // MARK: - 网络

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
        req.setValue("VitalityHotUpdate/2.0 iOS", forHTTPHeaderField: "User-Agent")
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
            if version.isEmpty || htmlUrl.isEmpty || !htmlUrl.hasPrefix("https://") {
                completion(["ok": false, "message": "更新清单格式不正确"])
                return
            }
            let local = self.activeVersion()
            completion([
                "ok": true,
                "version": version,
                "notes": obj["notes"] as? String ?? "",
                "url": htmlUrl,
                "sha256": (obj["sha256"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                "size": obj["size"] as? Int ?? 0,
                "localVersion": local,
                "updateAvailable": self.compareVersion(version, local) > 0
            ])
        }.resume()
    }

    @objc func check(_ call: CAPPluginCall) {
        fetchManifest(call.getString("url") ?? "") { result in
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

    // MARK: - 安装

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
        req.setValue("VitalityHotUpdate/2.0 iOS", forHTTPHeaderField: "User-Agent")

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
            if !expectedSha.isEmpty && self.sha256Hex(data) != expectedSha {
                fail("更新包校验失败（SHA-256 不一致）")
                return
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
                let readback = (try? Data(contentsOf: dst)) ?? Data()
                guard readback.count == data.count, self.sha256Hex(readback) == self.sha256Hex(data) else {
                    try? self.fm.removeItem(at: target)
                    fail("更新文件写入校验失败，请重试")
                    return
                }
            } catch {
                fail("更新文件写入失败：\(error.localizedDescription)")
                return
            }

            let prevPath = self.persistedPath()
            let prevValid = self.isValidHot(prevPath)
            let prevVersion = self.defaults.string(forKey: "version") ?? self.builtinVersion()
            self.defaults.set(prevValid ? prevPath : "", forKey: "prevPath")
            self.defaults.set(prevValid ? prevVersion : self.builtinVersion(), forKey: "prevVersion")
            self.defaults.set(version, forKey: "version")
            self.defaults.set(notes, forKey: "notes")
            self.defaults.set(Date().timeIntervalSince1970 * 1000, forKey: "installedAt")
            self.defaults.set(version, forKey: "pending")
            self.defaults.set(0, forKey: "hotBootAttempts")
            self.record("downloaded \(version) -> \(target.path)")

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                guard let vc = self.bridgeVC() else {
                    fail("更新切换失败：页面控制器未就绪，请重试")
                    return
                }
                self.cleanupOldHotDirs(keeping: [target.path, prevValid ? prevPath : ""])
                self.startWatchdog(version: version, path: target.path)
                // 先把结果交回旧页面，保证 JS 能显示“正在重启”
                call.resolve(["ok": true, "version": version])
                // 再由 Capacitor 自己把资源路径切到快照并重载 capacitor://localhost（原生桥始终可用）
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self = self else { return }
                    self.persistBase(target.path)
                    vc.setServerBasePath(path: target.path)
                    self.record("switch -> \(target.path)")
                }
            }
        }.resume()
    }

    @objc func reload(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { call.resolve(["ok": false]); return }
            let path = self.persistedPath()
            if self.isValidHot(path) { self.applyBase(path) } else { self.applyBuiltin() }
            call.resolve(["ok": true])
        }
    }

    @objc func reset(_ call: CAPPluginCall) {
        call.resolve(["ok": true])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self = self else { return }
            self.rollbackToBuiltin()
            self.deleteHotDirs(keeping: [])
            self.record("manual reset to builtin \(self.builtinVersion())")
        }
    }

    // MARK: - 看门狗与回滚

    private func startWatchdog(version: String, path: String) {
        cancelWatchdog()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let pending = self.defaults.string(forKey: "pending") ?? ""
            guard pending == version else { return }
            self.record("watchdog: \(version) not confirmed, rollback to builtin")
            self.rollbackToBuiltin()
        }
        watchdog = item
        DispatchQueue.main.asyncAfter(deadline: .now() + watchdogSeconds, execute: item)
    }

    private func cancelWatchdog() {
        watchdog?.cancel()
        watchdog = nil
    }

    private func rollbackToBuiltin(deleteFailed: Bool = false) {
        cancelWatchdog()
        let failed = persistedPath()
        for k in ["pending", "prevPath", "prevVersion", "version", "notes"] {
            defaults.removeObject(forKey: k)
        }
        defaults.set(0.0, forKey: "installedAt")
        defaults.set(0, forKey: "hotBootAttempts")
        applyBuiltin()
        if deleteFailed && !failed.isEmpty { try? fm.removeItem(atPath: failed) }
    }

    private func cleanupOldHotDirs(keeping: [String]) {
        deleteHotDirs(keeping: keeping)
    }

    private func deleteHotDirs(keeping: [String]) {
        let root = hotRoot()
        guard let list = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: []) else { return }
        let keep = Set(keeping.filter { !$0.isEmpty })
        for url in list where url.lastPathComponent.hasPrefix("hot-v") {
            if keep.contains(url.path) { continue }
            try? fm.removeItem(at: url)
        }
    }
}

extension HotUpdatePlugin: CAPBridgedPlugin {
    public var identifier: String { "HotUpdatePlugin" }
    public var jsName: String { "HotUpdate" }
    public var pluginMethods: [CAPPluginMethod] {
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
