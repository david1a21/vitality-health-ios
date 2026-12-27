import Foundation
import UIKit
import Security
import Capacitor
import Photos

/**
 * 元气健康 · AI 代理插件（iOS）
 * API Key 只保存在本机 Keychain（不参与 iCloud 备份同步），
 * 请求由 App 直接发往用户配置的 OpenAI 兼容接口，不经过任何中转服务器。
 */
@objc(AiBridgePlugin)
public class AiBridgePlugin: CAPPlugin {
    private let defaults = UserDefaults.standard
    private let baseKey = "vitality.ai.baseUrl"
    private let modelKey = "vitality.ai.model"
    private let keychainService = "com.zhu.vitality.ai"
    private let keychainAccount = "apiKey"
    private let defaultBase = "https://api.deepseek.com/chat/completions"
    private let defaultModel = "deepseek-chat"

    private func readKey() -> String {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    private func saveKey(_ key: String) -> Bool {
        let data = Data(key.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    private func clearKey() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount
        ]
        SecItemDelete(query as CFDictionary)
    }

    private func cfgJson() -> [String: Any] {
        let base = (defaults.string(forKey: baseKey)?.isEmpty == false ? defaults.string(forKey: baseKey)! : defaultBase)
        let model = (defaults.string(forKey: modelKey)?.isEmpty == false ? defaults.string(forKey: modelKey)! : defaultModel)
        return ["ok": true, "hasKey": !readKey().isEmpty, "baseUrl": base, "model": model]
    }

    @objc func aiConfig(_ call: CAPPluginCall) {
        call.resolve(cfgJson())
    }

    /* 仅供端侧同步加密前读取本机 Keychain 中已保存的 Key；JS 端立即 AES-GCM 加密，不落 localStorage。 */
    @objc func aiExport(_ call: CAPPluginCall) {
        var r = cfgJson()
        r["apiKey"] = readKey()
        call.resolve(r)
    }

    @objc func aiSave(_ call: CAPPluginCall) {
        let base = (call.getString("baseUrl") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let model = (call.getString("model") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let key = (call.getString("apiKey") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !base.hasPrefix("https://") {
            call.resolve(["ok": false, "message": "接口地址必须以 https:// 开头"])
            return
        }
        if model.isEmpty {
            call.resolve(["ok": false, "message": "请填写模型名称"])
            return
        }
        let existing = readKey()
        if !key.isEmpty {
            if !saveKey(key) {
                call.resolve(["ok": false, "message": "API Key 保存到 Keychain 失败"])
                return
            }
        } else if existing.isEmpty {
            call.resolve(["ok": false, "message": "请填写 API Key"])
            return
        }
        defaults.set(base, forKey: baseKey)
        defaults.set(model, forKey: modelKey)
        call.resolve(["ok": true, "hasKey": !readKey().isEmpty, "baseUrl": base, "model": model])
    }

    @objc func aiClear(_ call: CAPPluginCall) {
        clearKey()
        call.resolve(["ok": true, "hasKey": false])
    }

    private func errorMessage(from data: Data?, status: Int) -> String {
        guard let data = data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ""
        }
        if let err = obj["error"] as? [String: Any], let msg = err["message"] as? String { return msg }
        if let msg = obj["message"] as? String { return msg }
        if let msg = obj["error"] as? String { return msg }
        return ""
    }

    @objc func aiComplete(_ call: CAPPluginCall) {
        let system = call.getString("system") ?? ""
        let prompt = call.getString("prompt") ?? ""
        let maxTokens = max(64, min(4096, call.getInt("maxTokens", 1800)))
        let key = readKey().trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty {
            call.resolve(["ok": false, "code": "NO_KEY", "message": "还没有配置 API Key，请先到 AI 健康教练里配置"])
            return
        }
        let base = (defaults.string(forKey: baseKey) ?? defaultBase).trimmingCharacters(in: .whitespacesAndNewlines)
        let model = (defaults.string(forKey: modelKey) ?? defaultModel).trimmingCharacters(in: .whitespacesAndNewlines)
        if !base.hasPrefix("https://") || model.isEmpty {
            call.resolve(["ok": false, "code": "CFG", "message": "API 配置不完整，请重新填写"])
            return
        }
        if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            call.resolve(["ok": false, "message": "分析内容为空"])
            return
        }
        guard let url = URL(string: base) else {
            call.resolve(["ok": false, "code": "URL", "message": "接口地址格式不正确"])
            return
        }
        var messages: [[String: Any]] = []
        if !system.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            messages.append(["role": "system", "content": system])
        }
        messages.append(["role": "user", "content": prompt])
        let body: [String: Any] = [
            "model": model,
            "messages": messages,
            "temperature": 0.45,
            "max_tokens": maxTokens,
            "stream": false
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body, options: []) else {
            call.resolve(["ok": false, "message": "请求内容序列化失败"])
            return
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 120
        req.httpBody = bodyData
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("VitalityHealth/1.6 iOS", forHTTPHeaderField: "User-Agent")

        session.dataTask(with: req) { data, response, error in
            func finish(_ result: [String: Any]) {
                DispatchQueue.main.async { call.resolve(result) }
            }
            if let e = error as? URLError {
                if e.code == .timedOut {
                    finish(["ok": false, "code": "TIMEOUT", "message": "AI 响应超时，请重试或换一个更快的模型"])
                } else if e.code == .notConnectedToInternet || e.code == .networkConnectionLost || e.code == .cannotFindHost || e.code == .dnsLookupFailed {
                    finish(["ok": false, "code": "NET", "message": "网络不可用，请检查网络或接口地址"])
                } else if e.code == .secureConnectionFailed || e.code == .serverCertificateUntrusted || e.code == .serverCertificateHasBadDate {
                    finish(["ok": false, "code": "TLS", "message": "HTTPS 证书校验失败，请检查接口地址"])
                } else {
                    finish(["ok": false, "code": "ERR", "message": e.localizedDescription])
                }
                return
            }
            if let e = error {
                finish(["ok": false, "code": "ERR", "message": e.localizedDescription])
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if status < 200 || status >= 300 {
                let msg = self.errorMessage(from: data, status: status)
                if status == 401 || status == 403 {
                    finish(["ok": false, "code": "AUTH", "message": "API Key 无效或没有权限（HTTP \(status)）" + (msg.isEmpty ? "" : "：\(msg)")])
                } else if status == 404 {
                    finish(["ok": false, "code": "URL", "message": "接口地址或模型名不正确（HTTP 404）"])
                } else if status == 429 {
                    finish(["ok": false, "code": "LIMIT", "message": "请求太频繁或额度用完了（HTTP 429）" + (msg.isEmpty ? "" : "：\(msg)")])
                } else {
                    finish(["ok": false, "code": "HTTP", "message": "AI 服务返回 HTTP \(status)" + (msg.isEmpty ? "" : "：\(msg)")])
                }
                return
            }
            guard let data = data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                finish(["ok": false, "code": "PARSE", "message": "AI 返回内容无法解析，请检查接口是否兼容 OpenAI 格式"])
                return
            }
            var content = ""
            if let choices = obj["choices"] as? [[String: Any]], let first = choices.first,
               let message = first["message"] as? [String: Any] {
                if let s = message["content"] as? String {
                    content = s
                } else if let parts = message["content"] as? [[String: Any]] {
                    content = parts.compactMap { $0["text"] as? String }.joined()
                }
            }
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                let reasoning = obj["reasoning_content"] as? String ?? ""
                finish(["ok": false, "code": "EMPTY", "message": reasoning.isEmpty ? "AI 没有返回内容，请换个模型或重试" : "模型只返回了思考内容，请换用非推理模型（如 deepseek-chat / qwen-plus）"])
                return
            }
            finish(["ok": true, "text": trimmed, "model": model])
        }.resume()
    }

    // MARK: - 1.7.0 坚果云 WebDAV（账号与应用密码只随请求发送给坚果云）
    @objc func webdav(_ call: CAPPluginCall) {
        let method = (call.getString("method") ?? "GET").uppercased()
        let urlStr = call.getString("url") ?? ""
        let user = call.getString("user") ?? ""
        let pass = call.getString("pass") ?? ""
        let body = call.getString("body") ?? ""
        guard urlStr.hasPrefix("https://"), let url = URL(string: urlStr) else {
            call.resolve(["ok": false, "status": 0, "message": "同步地址必须以 https:// 开头"])
            return
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 30
        let authData = "\(user):\(pass)".data(using: .utf8) ?? Data()
        req.setValue("Basic \(authData.base64EncodedString())", forHTTPHeaderField: "Authorization")
        req.setValue("VitalityHealth/1.7 iOS WebDAV", forHTTPHeaderField: "User-Agent")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        if !body.isEmpty && (method == "PUT" || method == "POST" || method == "PROPPATCH") {
            req.httpBody = body.data(using: .utf8)
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }
        session.dataTask(with: req) { data, response, error in
            func finish(_ result: [String: Any]) {
                DispatchQueue.main.async { call.resolve(result) }
            }
            if let e = error as? URLError {
                let msg: String
                if e.code == .timedOut { msg = "连接坚果云超时，请检查网络后重试" }
                else if e.code == .notConnectedToInternet || e.code == .networkConnectionLost || e.code == .cannotFindHost || e.code == .dnsLookupFailed { msg = "网络不可用或无法解析坚果云地址" }
                else { msg = e.localizedDescription }
                finish(["ok": false, "status": 0, "message": msg])
                return
            }
            if let e = error {
                finish(["ok": false, "status": 0, "message": e.localizedDescription])
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            finish(["ok": status >= 200 && status < 300, "status": status, "body": text])
        }.resume()
    }

    // MARK: - 1.7.0 保存分享长图到系统相册
    @objc func saveImage(_ call: CAPPluginCall) {
        let b64 = call.getString("base64") ?? ""
        let name = call.getString("name") ?? "vitality-report.png"
        guard let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters), let image = UIImage(data: data) else {
            call.resolve(["ok": false, "message": "图片内容为空或无法解码"])
            return
        }
        func save() {
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAsset(from: image)
            }) { success, error in
                DispatchQueue.main.async {
                    if success {
                        call.resolve(["ok": true, "path": "相册 / 元气健康"])
                    } else {
                        call.resolve(["ok": false, "message": error?.localizedDescription ?? "保存到相册失败"])
                    }
                }
            }
        }
        if #available(iOS 14, *) {
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                if status == .authorized || status == .limited {
                    save()
                } else {
                    DispatchQueue.main.async { call.resolve(["ok": false, "message": "没有相册写入权限，请在系统设置中允许「元气健康」添加照片"]) }
                }
            }
        } else {
            PHPhotoLibrary.requestAuthorization { status in
                if status == .authorized { save() }
                else { DispatchQueue.main.async { call.resolve(["ok": false, "message": "没有相册写入权限"]) } }
            }
        }
    }
}

extension AiBridgePlugin: CAPBridgedPlugin {
    @objc public var identifier: String { "AiBridgePlugin" }
    @objc public var jsName: String { "AiBridge" }
    @objc public var pluginMethods: [CAPPluginMethod] {
        [
            CAPPluginMethod(name: "aiConfig", returnType: CAPPluginReturnPromise),
            CAPPluginMethod(name: "aiExport", returnType: CAPPluginReturnPromise),
            CAPPluginMethod(name: "aiSave", returnType: CAPPluginReturnPromise),
            CAPPluginMethod(name: "aiClear", returnType: CAPPluginReturnPromise),
            CAPPluginMethod(name: "aiComplete", returnType: CAPPluginReturnPromise),
            CAPPluginMethod(name: "webdav", returnType: CAPPluginReturnPromise),
            CAPPluginMethod(name: "saveImage", returnType: CAPPluginReturnPromise)
        ]
    }
}
