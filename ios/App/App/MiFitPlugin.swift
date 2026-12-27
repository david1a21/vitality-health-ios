import Foundation
import Capacitor
import CryptoKit
import Security
import UIKit

/**
 * 元气健康 · 小米运动健康云读取插件（iOS）
 * 与 Android MiFitPlugin 保持同一套非官方协议（参考开源项目 mifit 0.4.1, MIT）：
 * 账号凭据只保存在本机 UserDefaults，不写日志、不上传第三方；支持 Redmi Watch 5 同步到米家/小米运动健康云端的数据。
 */
@objc(MiFitPlugin)
public class MiFitPlugin: CAPPlugin {
    private let account = "https://account.xiaomi.com"
    private let sid = "miothealth"
    private let baseHost = "https://hlth.io.mi.com/"
    private let regions = ["cn", "sg", "de", "us", "ru", "i2"]
    private let defaults = UserDefaults.standard
    private let queue = DispatchQueue(label: "com.zhu.vitality.mifit", qos: .userInitiated)

    private struct ApiError: Error {
        let msg: String
        var auth = false
        var needConfirm = false
        var notifyUrl = ""
        init(_ m: String) { msg = m }
        init(_ m: String, auth: Bool) { msg = m; self.auth = auth }
    }

    // MARK: - 编码 / 加密工具

    private static func b64e(_ d: Data) -> String { return d.base64EncodedString() }
    private static func b64d(_ s: String) -> Data? {
        return Data(base64Encoded: s.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: "\r", with: ""), options: .ignoreUnknownCharacters)
    }
    private static func sha256b64(_ d: Data) -> String {
        return b64e(Data(SHA256.hash(data: d)))
    }
    private static func sha1b64(_ s: String) -> String {
        let d = Data(s.utf8)
        return b64e(Data(Insecure.SHA1.hash(data: d)))
    }
    private static func signedNonce(_ ssecurity: String, _ nonce: String) -> String {
        let a = b64d(ssecurity) ?? Data(), b = b64d(nonce) ?? Data()
        return sha256b64(a + b)
    }
    private static func uriPath(_ p: String) -> String {
        var path = p
        if let r = path.range(of: "://") {
            let after = path[r.upperBound...]
            if let slash = after.firstIndex(of: "/") { path = String(after[slash...]) } else { path = "/" }
        }
        if let q = path.firstIndex(of: "?") { path = String(path[..<q]) }
        return path
    }
    private static func buildSignature(_ method: String, _ path: String, _ params: [String: String], _ sn: String) -> String {
        var sb = method.uppercased() + "&" + uriPath(path)
        for k in params.keys.sorted() { sb += "&" + k + "=" + (params[k] ?? "") }
        sb += "&" + sn
        return sha1b64(sb)
    }
    private final class RC4 {
        private var s = [Int](repeating: 0, count: 256)
        private var i = 0
        private var j = 0
        init(_ keyBytes: Data) {
            let key = [UInt8](keyBytes)
            for k in 0..<256 { s[k] = k }
            if key.isEmpty { return }
            var jj = 0
            for k in 0..<256 {
                jj = (jj + s[k] + Int(key[k % key.count])) & 0xff
                let t = s[k]; s[k] = s[jj]; s[jj] = t
            }
            let drop = [UInt8](repeating: 0, count: 1024)
            _ = apply(drop)
        }
        func apply(_ data: [UInt8]) -> [UInt8] {
            var out = [UInt8](repeating: 0, count: data.count)
            for k in 0..<data.count {
                i = (i + 1) & 0xff
                j = (j + s[i]) & 0xff
                let t = s[i]; s[i] = s[j]; s[j] = t
                out[k] = data[k] ^ UInt8(s[(s[i] + s[j]) & 0xff])
            }
            return out
        }
        func apply(_ data: Data) -> Data { return Data(apply([UInt8](data))) }
    }
    private static func encryptQueryParams(_ method: String, _ path: String, _ params: [String: String], _ nonce: String, _ ssecurity: String) -> [String: String] {
        let sn = signedNonce(ssecurity, nonce)
        var plain: [String: String] = [:]
        for (k, v) in params where !k.isEmpty && !v.isEmpty { plain[k] = v }
        plain["rc4_hash__"] = buildSignature(method, path, plain, sn)
        let keys = plain.keys.sorted()
        let rc4 = RC4(b64d(sn) ?? Data())
        var enc: [String: String] = [:]
        for k in keys { enc[k] = b64e(rc4.apply(Data((plain[k] ?? "").utf8))) }
        enc["signature"] = buildSignature(method, path, enc, sn)
        enc["_nonce"] = nonce
        return enc
    }
    private static func decryptResponse(_ body: String, _ nonce: String, _ ssecurity: String) -> String {
        let sn = signedNonce(ssecurity, nonce)
        let raw = RC4(b64d(sn) ?? Data()).apply(b64d(body.trimmingCharacters(in: .whitespacesAndNewlines)) ?? Data())
        return String(data: raw, encoding: .utf8) ?? ""
    }
    private static func generateNonce() -> String {
        var raw = [UInt8](repeating: 0, count: 12)
        var rnd = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, 8, &rnd)
        for k in 0..<8 { raw[k] = rnd[k] }
        let minutes = UInt32(Date().timeIntervalSince1970 / 60.0)
        raw[8] = UInt8((minutes >> 24) & 0xff); raw[9] = UInt8((minutes >> 16) & 0xff)
        raw[10] = UInt8((minutes >> 8) & 0xff); raw[11] = UInt8(minutes & 0xff)
        return b64e(Data(raw))
    }
    private static func urlEnc(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._*")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
    private static func withQuery(_ url: String, _ params: [String: String]) -> String {
        var sb = url
        var first = !url.contains("?")
        for (k, v) in params {
            sb += first ? "?" : "&"; first = false
            sb += urlEnc(k) + "=" + urlEnc(v)
        }
        return sb
    }
    private static func newDeviceId() -> String {
        var b = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, 8, &b)
        return b.map { String(format: "%02X", $0) }.joined()
    }

    // MARK: - HTTP（不自动跟随重定向，手动收集 Set-Cookie）

    private final class Resp {
        var status = 0
        var body = ""
        var cookies: [String: String] = [:]
        var headers: [String: String] = [:]
        func header(_ name: String) -> String { return headers[name.lowercased()] ?? "" }
    }

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
        var cookies: [String: String] = [:]
        func collect(_ response: URLResponse?) {
            guard let h = response as? HTTPURLResponse else { return }
            for (k, v) in h.allHeaderFields {
                let key = String(describing: k).lowercased()
                if key == "set-cookie" {
                    Self.parseSetCookie(String(describing: v), into: &cookies)
                }
            }
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            collect(response)
            completionHandler(nil)
        }
        static func parseSetCookie(_ raw: String, into out: inout [String: String]) {
            // 多个 Set-Cookie 可能被逗号合并，只在“逗号后紧跟 name=”时拆分
            let parts = raw.components(separatedBy: ", ")
            for part in parts {
                let first = part.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespaces) ?? ""
                if let eq = first.firstIndex(of: "=") {
                    let name = String(first[..<eq]).trimmingCharacters(in: .whitespaces)
                    let val = String(first[first.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                    if !name.isEmpty && !val.isEmpty && name.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil { out[name] = val }
                }
            }
        }
    }

    private func httpGet(_ urlStr: String, headers: [String: String]? = nil, cookies: [String: String]? = nil, timeout: TimeInterval = 30) throws -> Resp {
        guard let url = URL(string: urlStr) else { throw ApiError("请求地址无效") }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        req.setValue("MiFit/1.0 (iOS; vitality-health)", forHTTPHeaderField: "User-Agent")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        if let h = headers { for (k, v) in h { req.setValue(v, forHTTPHeaderField: k) } }
        if let c = cookies, !c.isEmpty {
            req.setValue(c.map { "\($0.key)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout + 5
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.httpCookieAcceptPolicy = .never
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let delegate = NoRedirectDelegate()
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let sem = DispatchSemaphore(value: 0)
        var resp = Resp()
        var netErr: Error?
        let task = session.dataTask(with: req) { data, response, error in
            if let e = error { netErr = e }
            if let h = response as? HTTPURLResponse {
                resp.status = h.statusCode
                for (k, v) in h.allHeaderFields {
                    let key = String(describing: k).lowercased()
                    if resp.headers[key] == nil { resp.headers[key] = String(describing: v) }
                }
                delegate.collect(h)
            }
            if let d = data { resp.body = String(data: d, encoding: .utf8) ?? "" }
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + timeout + 8)
        if let e = netErr { throw e }
        resp.cookies = delegate.cookies
        // 最终响应上的 Set-Cookie 也要收集
        NoRedirectDelegate.parseSetCookie(resp.header("set-cookie"), into: &resp.cookies)
        return resp
    }

    private static func parseObj(_ body: String) throws -> [String: Any] {
        var b = (body).trimmingCharacters(in: .whitespacesAndNewlines)
        if b.hasPrefix("\u{FEFF}") { b.removeFirst() }
        if b.hasPrefix("&&&START&&&") { b = String(b.dropFirst("&&&START&&&".count)) }
        guard let d = b.data(using: .utf8), let obj = try JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            throw ApiError("小米返回的数据格式不正确")
        }
        return obj
    }
    private static func text(_ o: [String: Any]?, _ k: String) -> String {
        guard let v = o?[k], !(v is NSNull) else { return "" }
        if let s = v as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }
    private static func intOf(_ v: Any?) -> Int {
        guard let v = v, !(v is NSNull) else { return -999 }
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s.trimmingCharacters(in: .whitespaces)) ?? -999 }
        return -999
    }
    private static func boolOf(_ v: Any?) -> Bool {
        if let n = v as? NSNumber { return n.boolValue }
        if let s = v as? String { return s == "true" || s == "1" }
        return false
    }
    private static func longOf(_ v: Any?) -> Int64 {
        if let n = v as? NSNumber { return n.int64Value }
        if let s = v as? String { return Int64(s) ?? 0 }
        return 0
    }
    private static func doubleOf(_ v: Any?) -> Double {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s.trimmingCharacters(in: .whitespaces)) ?? 0 }
        return 0
    }

    // MARK: - 会话存储

    private func sessionDict() -> [String: String] {
        var out: [String: String] = [:]
        for k in ["userId", "cUserId", "serviceToken", "ssecurity", "passToken", "deviceId", "region", "locale"] {
            out[k] = defaults.string(forKey: "vitality_mifit_" + k) ?? ""
        }
        return out
    }
    private func saveSession(_ s: [String: Any]) {
        for k in ["userId", "cUserId", "serviceToken", "ssecurity", "passToken", "deviceId", "region", "locale"] {
            defaults.set(MiFitPlugin.text(s, k), forKey: "vitality_mifit_" + k)
        }
    }
    private func loadSession() -> [String: String]? {
        let s = sessionDict()
        return (s["serviceToken"] ?? "").isEmpty ? nil : s
    }

    // MARK: - 登录 / 续期

    private func parseLoginContent(_ r: Resp, _ known: [String: String]?) throws -> [String: String] {
        if r.status < 200 || r.status >= 300 { throw ApiError("小米账号请求失败（HTTP \(r.status)）") }
        let p = try MiFitPlugin.parseObj(r.body)
        let code = MiFitPlugin.intOf(p["code"])
        if code != 0 { throw ApiError("小米账号返回错误（code \(code)）") }
        let sec = MiFitPlugin.intOf(p["securityStatus"])
        if sec != -999 && sec != 0 {
            var nu = MiFitPlugin.text(p, "notificationUrl")
            if nu.hasPrefix("/") { nu = account + nu }
            var ex = ApiError("小米账号要求先完成安全确认"); ex.needConfirm = true; ex.notifyUrl = nu; throw ex
        }
        var userId = MiFitPlugin.text(p, "userId")
        if userId.isEmpty { userId = r.cookies["userId"] ?? "" }
        if userId.isEmpty { userId = known?["userId"] ?? "" }
        var passToken = MiFitPlugin.text(p, "passToken")
        if passToken.isEmpty { passToken = r.cookies["passToken"] ?? "" }
        if passToken.isEmpty { passToken = known?["passToken"] ?? "" }
        var cUserId = MiFitPlugin.text(p, "cUserId")
        if cUserId.isEmpty { cUserId = r.cookies["cUserId"] ?? "" }
        if cUserId.isEmpty { cUserId = known?["cUserId"] ?? "" }
        var ssecurity = MiFitPlugin.text(p, "ssecurity")
        var nonce = MiFitPlugin.text(p, "nonce")
        var location = MiFitPlugin.text(p, "location")
        // nonce 必须保留原始十进制文本（Json 数字可能丢精度）
        if let re = try? NSRegularExpression(pattern: "\"nonce\"\\s*:\\s*\"?(\\d+)\"?"), let m = re.firstMatch(in: r.body, range: NSRange(r.body.startIndex..., in: r.body)), let rr = Range(m.range(at: 1), in: r.body) {
            nonce = String(r.body[rr])
        }
        if ssecurity.isEmpty || nonce.isEmpty {
            let ep = r.header("extension-pragma")
            if !ep.isEmpty, let d = ep.data(using: .utf8) {
                if let obj = try? JSONSerialization.jsonObject(with: d), let pr = obj as? [String: Any] {
                    if ssecurity.isEmpty { ssecurity = MiFitPlugin.text(pr, "ssecurity") }
                    if nonce.isEmpty { nonce = MiFitPlugin.text(pr, "nonce") }
                }
            }
        }
        var missing: [String] = []
        if userId.isEmpty { missing.append("userId") }
        if passToken.isEmpty { missing.append("passToken") }
        if cUserId.isEmpty { missing.append("cUserId") }
        if ssecurity.isEmpty { missing.append("ssecurity") }
        if nonce.isEmpty { missing.append("nonce") }
        if location.isEmpty { missing.append("location") }
        if !missing.isEmpty { throw ApiError("登录结果缺少字段：" + missing.joined(separator: ",")) }
        return ["userId": userId, "passToken": passToken, "cUserId": cUserId, "ssecurity": ssecurity, "nonce": nonce, "location": location]
    }

    private func exchangeSts(_ login: [String: String], _ deviceId: String) throws -> [String: String] {
        let nonce = login["nonce"] ?? "", ssecurity = login["ssecurity"] ?? "", location = login["location"] ?? ""
        if !location.hasPrefix("https://") { throw ApiError("登录返回的 STS 地址不是 https，已拒绝") }
        let clientSign = MiFitPlugin.sha1b64("nonce=" + nonce + "&" + ssecurity)
        let url = location + (location.contains("?") ? "&" : "?") + "clientSign=" + MiFitPlugin.urlEnc(clientSign) + "&_userIdNeedEncrypt=true"
        let r = try httpGet(url, timeout: 30)
        if r.status != 200 && r.status != 302 { throw ApiError("换取服务令牌失败（HTTP \(r.status)）") }
        var token = r.cookies[sid + "_serviceToken"] ?? ""
        if token.isEmpty { token = r.cookies["serviceToken"] ?? "" }
        if token.isEmpty { throw ApiError("小米没有返回服务令牌，请重试") }
        var s: [String: String] = [:]
        s["userId"] = login["userId"] ?? ""; s["cUserId"] = login["cUserId"] ?? ""
        s["serviceToken"] = token; s["ssecurity"] = ssecurity; s["passToken"] = login["passToken"] ?? ""
        s["deviceId"] = deviceId; s["region"] = "cn"
        s["locale"] = r.cookies["locale"] ?? r.cookies["uLocale"] ?? ""
        return s
    }

    private func renewSession(_ old: [String: String]) throws -> [String: String] {
        let passToken = old["passToken"] ?? "", userId = old["userId"] ?? "", deviceId = old["deviceId"] ?? ""
        if passToken.isEmpty || userId.isEmpty { throw ApiError("登录已过期，请重新授权", auth: true) }
        var ck: [String: String] = ["userId": userId, "passToken": passToken]
        if !deviceId.isEmpty { ck["deviceId"] = deviceId }
        let r = try httpGet(account + "/pass/serviceLogin?sid=" + sid + "&_json=true", cookies: ck, timeout: 30)
        if r.status < 200 || r.status >= 300 { throw ApiError("登录续期失败（HTTP \(r.status)）", auth: true) }
        let known = ["userId": userId, "passToken": passToken, "cUserId": old["cUserId"] ?? ""]
        let login = try parseLoginContent(r, known)
        var fresh = try exchangeSts(login, deviceId)
        fresh["region"] = old["region"] ?? "cn"
        let loc = old["locale"] ?? ""
        fresh["locale"] = loc.isEmpty ? (fresh["locale"] ?? "") : loc
        saveSession(fresh)
        return fresh
    }

    // MARK: - 健康接口

    private func apiGetOnce(_ sess: [String: String], _ endpoint: String, _ data: [String: Any]?, _ signPathOverride: String?, _ basePath: String) throws -> [String: Any] {
        var region = sess["region"] ?? "cn"; if region.isEmpty { region = "cn" }
        var base = baseHost + basePath + endpoint
        if region != "cn", let r = base.range(of: "://") { base = base.replacingCharacters(in: r, with: "://" + region + ".") }
        let signPath = signPathOverride ?? ("/" + basePath + endpoint)
        let ssecurity = sess["ssecurity"] ?? "", nonce = MiFitPlugin.generateNonce()
        var plain: [String: String] = [:]
        if let d = data, let dj = try? JSONSerialization.data(withJSONObject: d), let ds = String(data: dj, encoding: .utf8) { plain["data"] = ds }
        let enc = MiFitPlugin.encryptQueryParams("GET", signPath, plain, nonce, ssecurity)
        let url = MiFitPlugin.withQuery(base, enc)
        var ck: [String: String] = ["serviceToken": sess["serviceToken"] ?? "", "cUserId": sess["cUserId"] ?? ""]
        if let u = sess["userId"], !u.isEmpty { ck["userId"] = u }
        if let l = sess["locale"], !l.isEmpty { ck["locale"] = l }
        let r = try httpGet(url, headers: ["region_tag": region], cookies: ck, timeout: 35)
        if r.status == 401 { throw ApiError("需要续期", auth: true) }
        if r.status < 200 || r.status >= 300 { throw ApiError("小米健康接口返回 HTTP \(r.status)") }
        let dec = MiFitPlugin.decryptResponse(r.body, nonce, ssecurity)
        let payload = try MiFitPlugin.parseObj(dec)
        let code = MiFitPlugin.intOf(payload["code"])
        if code != 0 {
            let msg = MiFitPlugin.text(payload, "message")
            throw ApiError("小米健康接口返回错误（code \(code)）" + (msg.isEmpty ? "" : "：" + msg))
        }
        return payload
    }

    private func apiGet(_ sess: inout [String: String], _ endpoint: String, _ data: [String: Any]?, _ signPathOverride: String? = nil, _ basePath: String = "app/v1/") throws -> [String: Any] {
        do { return try apiGetOnce(sess, endpoint, data, signPathOverride, basePath) }
        catch let ex as ApiError where ex.auth {
            let fresh = try renewSession(sess)
            for (k, v) in fresh { sess[k] = v }
            return try apiGetOnce(sess, endpoint, data, signPathOverride, basePath)
        }
    }

    private func getPaged(_ sess: inout [String: String], _ endpoint: String, _ data: [String: Any], listKey: String = "data_list") throws -> [[String: Any]] {
        var items: [[String: Any]] = []
        var req = data
        for _ in 0..<30 {
            Thread.sleep(forTimeInterval: 0.65)
            let payload = try apiGet(&sess, endpoint, req)
            let result = (payload["result"] as? [String: Any]) ?? payload
            if let list = result[listKey] as? [[String: Any]] { items.append(contentsOf: list) }
            if !MiFitPlugin.boolOf(result["has_more"]) { break }
            let next = MiFitPlugin.text(result, "next_key")
            if next.isEmpty || next == MiFitPlugin.text(req, "next_key") { break }
            req["next_key"] = next
        }
        return items
    }

    private func detectRegion(_ sess: [String: String]) -> String {
        for cand in regions {
            var probe = sess; probe["region"] = cand
            if let p = try? apiGetOnce(probe, "region/user_region", nil, "/region/user_region", "healthapp/"),
               let r = p["result"] as? [String: Any], MiFitPlugin.text(r, "region") == cand { return cand }
        }
        return "cn"
    }

    // MARK: - 日期工具

    private static func dayKey(_ d: Date) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current; f.dateFormat = "yyyy-MM-dd"; return f.string(from: d)
    }
    private static func utcMidnight(_ y: Int, _ m: Int, _ d: Int) -> Int64 {
        var c = DateComponents(); c.year = y; c.month = m; c.day = d; c.hour = 0; c.minute = 0; c.second = 0
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        return Int64((cal.date(from: c)?.timeIntervalSince1970) ?? 0)
    }
    private static func utcKeyOfLocal(_ day: String) -> Int64 {
        let p = day.split(separator: "-").compactMap { Int($0) }
        if p.count != 3 { return 0 }
        return utcMidnight(p[0], p[1], p[2])
    }
    private static func utcDateOfKey(_ sec: Int64) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")!; f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(sec)))
    }
    private static func nowMs() -> Int64 { return Int64(Date().timeIntervalSince1970 * 1000.0) }

    // MARK: - 插件方法（状态 / 登录）

    @objc func status(_ call: CAPPluginCall) {
        let s = sessionDict()
        call.resolve(["connected": !(s["serviceToken"] ?? "").isEmpty,
                      "lastSync": defaults.double(forKey: "vitality_mifit_lastSync"),
                      "region": (s["region"] ?? "cn").isEmpty ? "cn" : (s["region"] ?? "cn")])
    }

    @objc func logout(_ call: CAPPluginCall) {
        for k in ["userId", "cUserId", "serviceToken", "ssecurity", "passToken", "deviceId", "region", "locale", "lastSync"] {
            defaults.removeObject(forKey: "vitality_mifit_" + k)
        }
        call.resolve(["ok": true])
    }

    @objc func openUrl(_ call: CAPPluginCall) {
        guard let str = call.getString("url"), str.hasPrefix("https://"), let url = URL(string: str) else {
            call.resolve(["ok": false, "error": "授权地址无效"]); return
        }
        DispatchQueue.main.async {
            if UIApplication.shared.canOpenURL(url) { UIApplication.shared.open(url, options: [:], completionHandler: nil); call.resolve(["ok": true]) }
            else { call.resolve(["ok": false, "error": "没有可用浏览器，请手动复制链接打开"]) }
        }
    }

    @objc func openLogin(_ call: CAPPluginCall) {
        guard let str = call.getString("url"), str.hasPrefix("https://") else {
            call.resolve(["ok": false, "error": "授权地址无效"]); return
        }
        DispatchQueue.main.async {
            guard let top = self.topViewController() else { call.resolve(["ok": false, "error": "无法打开登录页"]); return }
            let vc = MiLoginViewController(urlString: str)
            vc.modalPresentationStyle = .fullScreen
            top.present(vc, animated: true) { call.resolve(["ok": true]) }
        }
    }

    @objc func closeLogin(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            MiLoginViewController.finishCurrent()
            call.resolve(["ok": true])
        }
    }

    private func topViewController() -> UIViewController? {
        var top: UIViewController? = bridge?.viewController
        if top == nil { top = UIApplication.shared.windows.first(where: { $0.isKeyWindow })?.rootViewController }
        while let p = top?.presentedViewController { top = p }
        return top
    }

    @objc func beginLogin(_ call: CAPPluginCall) {
        queue.async {
            do {
                let deviceId = MiFitPlugin.newDeviceId()
                let r = try self.httpGet(self.account + "/longPolling/loginUrl?sid=" + self.sid, cookies: ["deviceId": deviceId], timeout: 30)
                if r.status < 200 || r.status >= 300 { throw ApiError("申请授权失败（HTTP \(r.status)）") }
                let p = try MiFitPlugin.parseObj(r.body)
                let code = MiFitPlugin.intOf(p["code"])
                if code != 0 { throw ApiError("小米账号返回错误（code \(code)）") }
                let loginUrl = MiFitPlugin.text(p, "loginUrl"), lp = MiFitPlugin.text(p, "lp")
                if loginUrl.isEmpty || lp.isEmpty { throw ApiError("授权响应不完整，请重试") }
                DispatchQueue.main.async { call.resolve(["ok": true, "loginUrl": loginUrl, "lpUrl": lp, "deviceId": deviceId]) }
            } catch {
                let msg = self.safeMsg(error)
                DispatchQueue.main.async { call.resolve(["ok": false, "message": msg]) }
            }
        }
    }

    @objc func pollLogin(_ call: CAPPluginCall) {
        let lp = call.getString("lpUrl") ?? "", deviceId = call.getString("deviceId") ?? ""
        queue.async {
            do {
                if !lp.hasPrefix("https://") { throw ApiError("授权会话无效，请重试") }
                var ck: [String: String] = [:]; if !deviceId.isEmpty { ck["deviceId"] = deviceId }
                let r = try self.httpGet(lp, cookies: ck, timeout: 125)
                let login = try self.parseLoginContent(r, nil)
                var sess = try self.exchangeSts(login, deviceId)
                sess["region"] = self.detectRegion(sess)
                self.saveSession(sess)
                DispatchQueue.main.async { call.resolve(["ok": true, "region": (sess["region"] ?? "cn")]) }
            } catch let e as ApiError {
                var out: [String: Any] = ["ok": false, "message": e.msg]
                if e.needConfirm { out["needConfirm"] = true; out["url"] = e.notifyUrl }
                DispatchQueue.main.async { call.resolve(out) }
            } catch {
                let msg = self.safeMsg(error)
                DispatchQueue.main.async { call.resolve(["ok": false, "message": msg]) }
            }
        }
    }

    private func safeMsg(_ error: Error) -> String {
        if let e = error as? ApiError { return e.msg }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut: return "等待超时：请在小浏览器里完成登录/授权后再返回重试"
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return "网络不可用，请检查网络后重试"
            case NSURLErrorCannotConnectToHost: return "网络连接失败，请检查网络后重试"
            case NSURLErrorNetworkConnectionLost: return "网络中断，请重试"
            default: return "网络错误，请检查网络后重试"
            }
        }
        return error.localizedDescription
    }

    // MARK: - 拉取健康数据

    @objc func fetchData(_ call: CAPPluginCall) {
        let days = max(3, min(30, call.getInt("days") ?? 14))
        queue.async {
            var out: [String: Any] = [:]
            do {
                guard var sess = self.loadSession() else {
                    DispatchQueue.main.async { call.resolve(["ok": false, "code": "AUTH", "message": "还没连接小米运动健康，请先授权"]) }
                    return
                }
                let data = try self.fetchAll(&sess, days)
                self.defaults.set(Date().timeIntervalSince1970 * 1000.0, forKey: "vitality_mifit_lastSync")
                out = ["ok": true, "fetchedAt": MiFitPlugin.nowMs()]
                for k in ["days", "hr", "hrDay", "empty", "message", "counts", "workouts", "workoutError"] { if let v = data[k] { out[k] = v } }
            } catch let e as ApiError {
                out = ["ok": false, "code": e.auth ? "AUTH" : "API", "message": e.auth ? "小米登录已过期，请重新授权一次" : e.msg]
            } catch {
                out = ["ok": false, "code": "ERROR", "message": self.safeMsg(error)]
            }
            DispatchQueue.main.async { call.resolve(out) }
        }
    }

    private func blankDay(_ day: String) -> [String: Any] {
        return ["day": day, "hrLast": 0, "hrMin": 0, "hrMax": 0, "resting": 0, "steps": 0, "kcal": 0,
                "spo2": 0, "spo2Min": 0, "stress": 0, "stressMax": 0, "sleep": NSNull(), "relax": 0, "updated": 0]
    }

    private func fetchAll(_ sess: inout [String: String], _ days: Int) throws -> [String: Any] {
        let cal = Calendar.current
        let now = Date()
        let first = cal.date(byAdding: .day, value: -(days - 1), to: now) ?? now
        let today = MiFitPlugin.dayKey(now), firstDay = MiFitPlugin.dayKey(first)
        let cNow = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: now)
        let cFirst = cal.dateComponents([.year, .month, .day], from: first)
        let startKey = MiFitPlugin.utcMidnight(cFirst.year ?? 1970, cFirst.month ?? 1, cFirst.day ?? 1)
        let endKey = MiFitPlugin.utcMidnight(cNow.year ?? 1970, cNow.month ?? 1, cNow.day ?? 1)
        let windowStart = startKey - 86400, windowEnd = endKey

        var map: [String: [String: Any]] = [:]
        var touched = Set<String>()
        var counts: [String: Int] = ["sleep": 0, "hr": 0, "spo2": 0, "stress": 0, "steps": 0, "kcal": 0, "workouts": 0]

        // 单次运动：接口列表键是 sport_records；value 内还有一层 JSON。
        var workouts: [[String: Any]] = []
        var workoutError = ""
        do {
            let sportEnd = Int64(Date().timeIntervalSince1970)
            let rows = try getPaged(&sess, "data/get_sport_records_by_time", [
                "start_time": startKey - 1, "end_time": sportEnd, "reverse": true, "limit": 50
            ], listKey: "sport_records")
            for row in rows {
                if MiFitPlugin.boolOf(row["deleted"]) { continue }
                let outerTime = MiFitPlugin.longOf(row["time"])
                let raw = MiFitPlugin.text(row, "value")
                guard !raw.isEmpty, let data = raw.data(using: .utf8),
                      let val = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                var start = MiFitPlugin.longOf(val["start_time"])
                if start == 0 { start = outerTime }
                if start < startKey || start > sportEnd + 120 { continue }
                var duration = max(Int64(0), MiFitPlugin.longOf(val["duration"]))
                var end = MiFitPlugin.longOf(val["end_time"])
                if end <= start && duration > 0 { end = start + duration }
                if duration <= 0 && end > start { duration = end - start }
                if end < start { end = start }
                if duration < 30 { continue }
                let sport = MiFitPlugin.intOf(val["sport_type"])
                let sourceKey = MiFitPlugin.text(row, "key")
                // sid 是来源设备 ID，同一设备的所有运动会相同，不能作为单次记录主键。
                let id = (sourceKey.isEmpty ? "workout" : sourceKey) + "-" + String(start) + "-" + String(sport)
                workouts.append([
                    "id": "mi:" + id, "start": start * 1000, "end": end * 1000,
                    "sec": duration, "sportCode": sport, "protoType": MiFitPlugin.intOf(val["proto_type"]),
                    "sourceKey": sourceKey, "distance": max(0, MiFitPlugin.doubleOf(val["distance"])),
                    "kcal": max(0, MiFitPlugin.intOf(val["calories"])),
                    "totalKcal": max(0, MiFitPlugin.intOf(val["total_cal"])),
                    "hrAvg": max(0, MiFitPlugin.intOf(val["avg_hrm"])),
                    "hrMax": max(0, MiFitPlugin.intOf(val["max_hrm"])),
                    "hrMin": max(0, MiFitPlugin.intOf(val["min_hrm"])),
                    "steps": max(0, MiFitPlugin.intOf(val["steps"])),
                    "pace": max(0, MiFitPlugin.intOf(val["avg_pace"])), "src": "mifit"
                ])
                counts["workouts"] = (counts["workouts"] ?? 0) + 1
            }
        } catch let e as ApiError {
            if e.auth { throw e }
            workoutError = e.msg
        } catch { workoutError = error.localizedDescription }

        func dayRef(_ day: String) -> [String: Any] {
            if let d = map[day] { return d }
            let d = blankDay(day); map[day] = d; return d
        }

        let keys = ["steps", "calories", "heart_rate", "spo2", "stress", "sleep"]
        for key in keys {
            let q: [String: Any] = ["tag": "daily_report", "key": key, "reverse": true, "limit": 50, "start_time": windowStart, "end_time": windowEnd]
            let rows = try getPaged(&sess, "data/get_aggregated_fitness_data_by_time", q)
            for row in rows {
                let rt = MiFitPlugin.longOf(row["time"]); if rt <= 0 { continue }
                let day = MiFitPlugin.utcDateOfKey(rt)
                if day < firstDay || day > today { continue }
                let raw = MiFitPlugin.text(row, "value"); if raw.isEmpty { continue }
                guard let rd = raw.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: rd), let val = obj as? [String: Any] else { continue }
                var d = dayRef(day)
                if key == "steps" {
                    let steps = max(0, MiFitPlugin.intOf(val["steps"]))
                    if steps > 0 { d["steps"] = steps; touched.insert(day); counts["steps"] = (counts["steps"] ?? 0) + 1 }
                    let sc = max(0, MiFitPlugin.intOf(val["calories"]))
                    if sc > (MiFitPlugin.intOf(d["kcal"])) { d["kcal"] = sc }
                } else if key == "calories" {
                    let kcal = max(0, MiFitPlugin.intOf(val["calories"]))
                    if kcal > 0 { d["kcal"] = max(kcal, MiFitPlugin.intOf(d["kcal"])); touched.insert(day); counts["kcal"] = (counts["kcal"] ?? 0) + 1 }
                } else if key == "heart_rate" {
                    let avg = max(0, MiFitPlugin.intOf(val["avg_hr"])), mx = max(0, MiFitPlugin.intOf(val["max_hr"])), mn = max(0, MiFitPlugin.intOf(val["min_hr"])), rhr = max(0, MiFitPlugin.intOf(val["avg_rhr"]))
                    if avg > 0 { d["hrLast"] = avg; touched.insert(day); counts["hr"] = (counts["hr"] ?? 0) + 1 }
                    if mx > 0 { d["hrMax"] = mx }
                    if mn > 0 { d["hrMin"] = mn }
                    if rhr > 0 { d["resting"] = rhr }
                } else if key == "spo2" {
                    let avg = max(0, MiFitPlugin.intOf(val["avg_spo2"])), mn = max(0, MiFitPlugin.intOf(val["min_spo2"]))
                    if avg > 0 { d["spo2"] = avg; touched.insert(day); counts["spo2"] = (counts["spo2"] ?? 0) + 1 }
                    if mn > 0 { d["spo2Min"] = mn }
                } else if key == "stress" {
                    let avg = max(0, MiFitPlugin.intOf(val["avg_stress"])), mx = max(0, MiFitPlugin.intOf(val["max_stress"]))
                    if avg > 0 { d["stress"] = avg; touched.insert(day); counts["stress"] = (counts["stress"] ?? 0) + 1 }
                    if mx > 0 { d["stressMax"] = mx }
                } else if key == "sleep" {
                    let dur = max(0, MiFitPlugin.intOf(val["total_duration"]))
                    if dur > 0 {
                        var sl: [String: Any] = [:]
                        sl["dur"] = dur * 60
                        sl["deep"] = max(0, MiFitPlugin.intOf(val["sleep_deep_duration"])) * 60
                        sl["light"] = max(0, MiFitPlugin.intOf(val["sleep_light_duration"])) * 60
                        sl["rem"] = max(0, MiFitPlugin.intOf(val["sleep_rem_duration"])) * 60
                        sl["awake"] = max(0, MiFitPlugin.intOf(val["sleep_awake_duration"])) * 60
                        var bed: Int64 = 0, wake: Int64 = 0
                        if let segs = val["segment_details"] as? [[String: Any]], let sg = segs.first {
                            bed = MiFitPlugin.longOf(sg["bedtime"]); wake = MiFitPlugin.longOf(sg["wake_up_time"])
                        }
                        sl["start"] = bed > 0 ? bed * 1000 : 0
                        sl["end"] = wake > 0 ? wake * 1000 : 0
                        d["sleep"] = sl; touched.insert(day); counts["sleep"] = (counts["sleep"] ?? 0) + 1
                    }
                }
                map[day] = d
            }
        }

        // 今日心率原始采样点
        var hrItems: [[String: Any]] = []
        let nowSec = Int64(Date().timeIntervalSince1970)
        let hour = Int64(cNow.hour ?? 0), minute = Int64(cNow.minute ?? 0), sec = Int64(cNow.second ?? 0)
        let todayStart = nowSec - (hour * 3600 + minute * 60 + sec)
        do {
            let q: [String: Any] = ["key": "heart_rate", "start_time": todayStart - 86400, "end_time": nowSec, "reverse": true]
            let rows = try getPaged(&sess, "data/get_fitness_data_by_time", q)
            var samples: [Int64: Int] = [:]
            for row in rows {
                let ot = MiFitPlugin.longOf(row["time"]); if ot < todayStart - 3600 || ot > nowSec + 120 { continue }
                let raw = MiFitPlugin.text(row, "value"); if raw.isEmpty { continue }
                guard let rd = raw.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: rd), let val = obj as? [String: Any] else { continue }
                var t = MiFitPlugin.longOf(val["time"]); if t < todayStart - 120 || t > nowSec + 120 { t = ot }
                let bpm = val["bpm"] != nil ? MiFitPlugin.intOf(val["bpm"]) : MiFitPlugin.intOf(val["heart_rate"])
                if bpm <= 20 || bpm > 260 { continue }
                samples[t] = bpm
            }
            var minBpm = 0, maxBpm = 0, lastBpm = 0
            for t in samples.keys.sorted() {
                let b = samples[t] ?? 0
                hrItems.append(["t": t, "v": b])
                if minBpm == 0 || b < minBpm { minBpm = b }
                if b > maxBpm { maxBpm = b }
                lastBpm = b
            }
            if hrItems.count > 220 { hrItems = Array(hrItems.suffix(220)) }
            if lastBpm > 0 {
                var d = dayRef(today)
                let oldMin = MiFitPlugin.intOf(d["hrMin"]), oldMax = MiFitPlugin.intOf(d["hrMax"])
                d["hrLast"] = lastBpm
                d["hrMin"] = oldMin > 0 ? min(oldMin, minBpm) : minBpm
                d["hrMax"] = max(oldMax, maxBpm)
                map[today] = d; touched.insert(today)
            }
        } catch let e as ApiError { if e.auth { throw e } } catch { /* 原始采样失败不影响日汇总 */ }

        let nowMs = MiFitPlugin.nowMs()
        var arr: [[String: Any]] = []
        for day in map.keys.sorted() where touched.contains(day) {
            if var d = map[day] { d["updated"] = nowMs; arr.append(d) }
        }
        var out: [String: Any] = ["days": arr, "hrDay": today, "hr": hrItems, "workouts": workouts, "empty": arr.isEmpty && workouts.isEmpty, "counts": counts]
        if !workoutError.isEmpty { out["workoutError"] = workoutError }
        if arr.isEmpty && workouts.isEmpty { out["message"] = "已连接小米账号，但云端最近 \(days) 天没有返回健康或运动记录。请先在「小米运动健康」里下拉同步一次手表，再回来重试。" }
        return out
    }
}

extension MiFitPlugin: CAPBridgedPlugin {
    @objc public var identifier: String { "MiFitPlugin" }
    @objc public var jsName: String { "MiFit" }
    @objc public var pluginMethods: [CAPPluginMethod] {
        [
            CAPPluginMethod(name: "status", returnType: CAPPluginReturnPromise),
            CAPPluginMethod(name: "logout", returnType: CAPPluginReturnPromise),
            CAPPluginMethod(name: "openUrl", returnType: CAPPluginReturnPromise),
            CAPPluginMethod(name: "openLogin", returnType: CAPPluginReturnPromise),
            CAPPluginMethod(name: "closeLogin", returnType: CAPPluginReturnPromise),
            CAPPluginMethod(name: "beginLogin", returnType: CAPPluginReturnPromise),
            CAPPluginMethod(name: "pollLogin", returnType: CAPPluginReturnPromise),
            CAPPluginMethod(name: "fetchData", returnType: CAPPluginReturnPromise)
        ]
    }
}