import UIKit
import WebKit

/**
 * 元气健康 · 内置小米账号登录页（iOS）
 * 与 Android MiLoginActivity 对应：只加载 https 的小米账号页面，登录完成后由后台 pollLogin 自动收取凭据并关闭。
 */
final class MiLoginViewController: UIViewController, WKNavigationDelegate, WKUIDelegate {
    private static weak var current: MiLoginViewController?
    private let urlString: String
    private var webView: WKWebView!
    private var progress: UIProgressView!
    private var errorView: UIView!
    private var errorLabel: UILabel!
    private var closeTimer: DispatchWorkItem?

    init(urlString: String) {
        self.urlString = urlString
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static func finishCurrent() {
        DispatchQueue.main.async {
            if let c = current, c.presentingViewController != nil || c.view.window != nil { c.dismiss(animated: true, completion: nil) }
            current = nil
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        MiLoginViewController.current = self
        view.backgroundColor = .white

        let bar = UIView()
        bar.backgroundColor = UIColor(red: 14/255.0, green: 27/255.0, blue: 32/255.0, alpha: 1)
        bar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar)

        let title = UILabel()
        title.text = "小米账号登录"
        title.textColor = .white
        title.font = UIFont.boldSystemFont(ofSize: 17)
        title.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(title)

        let close = UIButton(type: .system)
        close.setTitle("关闭", for: .normal)
        close.setTitleColor(UIColor(red: 125/255.0, green: 227/255.0, blue: 198/255.0, alpha: 1), for: .normal)
        close.titleLabel?.font = UIFont.systemFont(ofSize: 16, weight: .semibold)
        close.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        close.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(close)

        let safariBarButton = UIButton(type: .system)
        safariBarButton.setTitle("浏览器打开", for: .normal)
        safariBarButton.setTitleColor(UIColor(red: 125/255.0, green: 227/255.0, blue: 198/255.0, alpha: 0.82), for: .normal)
        safariBarButton.titleLabel?.font = UIFont.systemFont(ofSize: 14, weight: .medium)
        safariBarButton.translatesAutoresizingMaskIntoConstraints = false
        safariBarButton.addTarget(self, action: #selector(openInSafari), for: .touchUpInside)
        bar.addSubview(safariBarButton)

        progress = UIProgressView(progressViewStyle: .bar)
        progress.progressTintColor = UIColor(red: 31/255.0, green: 197/255.0, blue: 155/255.0, alpha: 1)
        progress.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(progress)

        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.preferences.javaScriptEnabled = true
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = true
        if #available(iOS 14.0, *) {
            cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        }
        webView = WKWebView(frame: .zero, configuration: cfg)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.translatesAutoresizingMaskIntoConstraints = false
        let osVersion = UIDevice.current.systemVersion.replacingOccurrences(of: ".", with: "_")
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS \(osVersion) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 Safari/604.1"
        view.addSubview(webView)

        errorView = UIView()
        errorView.backgroundColor = .white
        errorView.isHidden = true
        errorView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(errorView)

        errorLabel = UILabel()
        errorLabel.numberOfLines = 0
        errorLabel.textAlignment = .center
        errorLabel.font = UIFont.systemFont(ofSize: 14, weight: .medium)
        errorLabel.textColor = UIColor(red: 80/255.0, green: 96/255.0, blue: 92/255.0, alpha: 1)
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        errorView.addSubview(errorLabel)

        let retryButton = UIButton(type: .system)
        retryButton.setTitle("重新加载", for: .normal)
        retryButton.titleLabel?.font = UIFont.systemFont(ofSize: 16, weight: .semibold)
        retryButton.setTitleColor(.white, for: .normal)
        retryButton.backgroundColor = UIColor(red: 10/255.0, green: 147/255.0, blue: 117/255.0, alpha: 1)
        retryButton.layer.cornerRadius = 14
        retryButton.translatesAutoresizingMaskIntoConstraints = false
        retryButton.addTarget(self, action: #selector(retryLoad), for: .touchUpInside)
        errorView.addSubview(retryButton)

        let safariButton = UIButton(type: .system)
        safariButton.setTitle("改用系统浏览器", for: .normal)
        safariButton.titleLabel?.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        safariButton.setTitleColor(UIColor(red: 10/255.0, green: 147/255.0, blue: 117/255.0, alpha: 1), for: .normal)
        safariButton.translatesAutoresizingMaskIntoConstraints = false
        safariButton.addTarget(self, action: #selector(openInSafari), for: .touchUpInside)
        errorView.addSubview(safariButton)

        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: view.topAnchor),
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: guide.topAnchor, constant: 48),
            title.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 16),
            title.centerYAnchor.constraint(equalTo: guide.topAnchor, constant: 24),
            close.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -16),
            close.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            safariBarButton.trailingAnchor.constraint(equalTo: close.leadingAnchor, constant: -14),
            safariBarButton.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            progress.topAnchor.constraint(equalTo: bar.bottomAnchor),
            progress.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            progress.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            progress.heightAnchor.constraint(equalToConstant: 3),
            webView.topAnchor.constraint(equalTo: progress.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            errorView.topAnchor.constraint(equalTo: progress.bottomAnchor),
            errorView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            errorView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            errorView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            errorLabel.leadingAnchor.constraint(equalTo: errorView.leadingAnchor, constant: 32),
            errorLabel.trailingAnchor.constraint(equalTo: errorView.trailingAnchor, constant: -32),
            errorLabel.centerYAnchor.constraint(equalTo: errorView.centerYAnchor, constant: -28),
            retryButton.topAnchor.constraint(equalTo: errorLabel.bottomAnchor, constant: 18),
            retryButton.centerXAnchor.constraint(equalTo: errorView.centerXAnchor),
            retryButton.widthAnchor.constraint(equalToConstant: 132),
            retryButton.heightAnchor.constraint(equalToConstant: 46),
            safariButton.topAnchor.constraint(equalTo: retryButton.bottomAnchor, constant: 14),
            safariButton.centerXAnchor.constraint(equalTo: errorView.centerXAnchor)
        ])

        if let url = URL(string: urlString) {
            webView.load(URLRequest(url: url))
        } else {
            dismiss(animated: true, completion: nil)
        }
    }

    @objc private func closeTapped() {
        dismiss(animated: true, completion: nil)
    }

    @objc private func retryLoad() {
        errorView.isHidden = true
        progress.isHidden = false
        progress.setProgress(0.15, animated: false)
        if let url = URL(string: urlString) {
            webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 30))
        }
    }

    @objc private func openInSafari() {
        guard let url = URL(string: urlString) else { return }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    private func showLoadError(_ error: Error?) {
        progress.isHidden = true
        let detail = error?.localizedDescription ?? "页面没有返回内容"
        errorLabel.text = "小米登录页加载失败。\n\(detail)\n\n请检查网络后重试；若多次失败，可关闭后改用系统浏览器授权。"
        errorView.isHidden = false
    }

    deinit {
        closeTimer?.cancel()
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.configuration.websiteDataStore.httpCookieStore.getAllCookies { _ in }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        progress.setProgress(1, animated: true)
        progress.isHidden = true
        errorView.isHidden = true
        let u = webView.url?.absoluteString ?? ""
        // 登录完成后小米会跳到 STS 或 longPolling/login；给页面 3 秒完成握手后自动关闭
        if u.contains("account.xiaomi.com/sts") || u.contains("ak.account.xiaomi.com/longPolling/login") {
            closeTimer?.cancel()
            let t = DispatchWorkItem { [weak self] in self?.dismiss(animated: true, completion: nil) }
            closeTimer = t
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: t)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        showLoadError(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        showLoadError(error)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        errorView.isHidden = true
        progress.isHidden = false
        progress.setProgress(0.15, animated: true)
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {}

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            if url.scheme == "http" || url.scheme == "https" {
                webView.load(navigationAction.request)
            } else {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
        }
        return nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let scheme = (url.scheme ?? "").lowercased()
        if scheme == "https" || scheme == "http" || scheme == "about" {
            decisionHandler(.allow)
            return
        }
        // 小米页面可能尝试跳转到米家/小米运动健康等 App 授权 scheme；不能静默 cancel 成白屏。
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
        decisionHandler(.cancel)
    }
}