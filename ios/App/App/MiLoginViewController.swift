import UIKit
import WebKit

/**
 * 元气健康 · 内置小米账号登录页（iOS）
 * 与 Android MiLoginActivity 对应：只加载 https 的小米账号页面，登录完成后由后台 pollLogin 自动收取凭据并关闭。
 */
final class MiLoginViewController: UIViewController, WKNavigationDelegate {
    private static weak var current: MiLoginViewController?
    private let urlString: String
    private var webView: WKWebView!
    private var progress: UIProgressView!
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

        progress = UIProgressView(progressViewStyle: .bar)
        progress.progressTintColor = UIColor(red: 31/255.0, green: 197/255.0, blue: 155/255.0, alpha: 1)
        progress.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(progress)

        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.preferences.javaScriptEnabled = true
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = true
        webView = WKWebView(frame: .zero, configuration: cfg)
        webView.navigationDelegate = self
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)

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
            progress.topAnchor.constraint(equalTo: bar.bottomAnchor),
            progress.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            progress.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            progress.heightAnchor.constraint(equalToConstant: 3),
            webView.topAnchor.constraint(equalTo: progress.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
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

    deinit {
        closeTimer?.cancel()
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.configuration.websiteDataStore.httpCookieStore.getAllCookies { _ in }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        progress.setProgress(1, animated: true)
        progress.isHidden = true
        let u = webView.url?.absoluteString ?? ""
        // 登录完成后小米会跳到 STS 或 longPolling/login；给页面 3 秒完成握手后自动关闭
        if u.contains("account.xiaomi.com/sts") || u.contains("ak.account.xiaomi.com/longPolling/login") {
            closeTimer?.cancel()
            let t = DispatchWorkItem { [weak self] in self?.dismiss(animated: true, completion: nil) }
            closeTimer = t
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: t)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {}
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {}
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        progress.isHidden = false
        progress.setProgress(0.15, animated: true)
    }
    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {}

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let u = navigationAction.request.url?.absoluteString ?? ""
        if u.isEmpty || u.hasPrefix("https://") || u.hasPrefix("about:") {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }
}