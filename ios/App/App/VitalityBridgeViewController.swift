import UIKit
import Capacitor
import WebKit

/// 兼容 Xcode 16 / iOS 13 部署目标：iOS 26 的 UIGlassEffect 仅在运行时存在时调用。
@objc private protocol DynamicUIGlassEffect {
    init(style: Int)
    var isInteractive: Bool { get set }
    var tintColor: UIColor? { get set }
}

/// Capacitor 默认只允许 capacitor://localhost 顶层导航，会取消 file://。
/// 本代理仅放行元气热更新的本地 file 页面，其余导航仍完整交给 Capacitor 原委托，
/// 包括插件分发、JS 桥 reset、外链拦截和加载状态维护。
private final class VitalityNavigationDelegateProxy: NSObject, WKNavigationDelegate {
    private weak var original: WebViewDelegationHandler?
    init(original: WebViewDelegationHandler) { self.original = original }
    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let original = original, original.responds(to: aSelector) { return original }
        return super.forwardingTarget(for: aSelector)
    }
    override func responds(to aSelector: Selector!) -> Bool {
        return super.responds(to: aSelector) || (original?.responds(to: aSelector) ?? false)
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.request.url?.scheme == "file" {
            decisionHandler(.allow)
            return
        }
        original?.webView(webView, decidePolicyFor: navigationAction, decisionHandler: decisionHandler)
    }
}

/// 元气健康 iOS 桥控制器：
/// 1. 注册小米运动健康、Apple 健康、AI 代理与热更新插件；
/// 2. 用系统 UITabBar + iOS 26 Liquid Glass（旧系统回退系统磨砂材质）接管固定底部导航。
class VitalityBridgeViewController: CAPBridgeViewController, UITabBarDelegate, WKScriptMessageHandler {
    private var nativeTabBar: UITabBar?
    private var tabItems: [String: UITabBarItem] = [:]
    private var chromeConfigured = false
    private var navigationProxy: VitalityNavigationDelegateProxy?
    private var barHidden = false

    private let tabIDs = ["today", "analysis", "records", "plan", "me"]
    private let tabTitles = ["今日", "分析", "记录", "计划", "我的"]
    private let tabSymbols = ["house.fill", "chart.bar.fill", "doc.text.fill", "calendar", "person.fill"]

    override func viewDidLoad() {
        super.viewDidLoad()
        if let original = webView?.navigationDelegate as? WebViewDelegationHandler {
            let proxy = VitalityNavigationDelegateProxy(original: original)
            navigationProxy = proxy
            webView?.navigationDelegate = proxy
        }
        // 1.9.1：1.9.0 的原生 UITabBar 在部分真机上出现图标缺失、安全区叠加和背景异常。
        // 先停用未通过真机验收的原生接管，底部导航恢复为已适配安全区的 Web 导航。
        // 系统玻璃 TabBar 会在后续版本完成真机视觉验收后再重新启用。
        // setupNativeTabBar()
    }

    override open func capacitorDidLoad() {
        super.capacitorDidLoad()
        bridge?.registerPluginInstance(AppleHealthPlugin())
        bridge?.registerPluginInstance(AiBridgePlugin())
        bridge?.registerPluginInstance(HotUpdatePlugin())
        bridge?.registerPluginInstance(MiFitPlugin())
        // 同步停用会隐藏 Web #tabs 的注入脚本，避免原生栏与 Web 导航互相接管。
        // installChromeBridgeScript()
    }

    // MARK: - 原生玻璃底部导航

    private func setupNativeTabBar() {
        guard nativeTabBar == nil else { return }

        let bar = UITabBar(frame: .zero)
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.delegate = self
        bar.tintColor = UIColor(red: 0.035, green: 0.565, blue: 0.455, alpha: 1.0)
        bar.unselectedItemTintColor = UIColor.secondaryLabel
        bar.backgroundImage = UIImage()
        bar.shadowImage = UIImage()
        bar.clipsToBounds = true

        let appearance = UITabBarAppearance()
        appearance.configureWithTransparentBackground()
        appearance.backgroundColor = UIColor.clear
        appearance.shadowColor = UIColor.black.withAlphaComponent(0.06)
        bar.standardAppearance = appearance
        if #available(iOS 15.0, *) {
            bar.scrollEdgeAppearance = appearance
        }

        let glassBackground = UIVisualEffectView(effect: makeGlassEffect())
        glassBackground.translatesAutoresizingMaskIntoConstraints = false
        glassBackground.isUserInteractionEnabled = false
        bar.insertSubview(glassBackground, at: 0)
        NSLayoutConstraint.activate([
            glassBackground.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            glassBackground.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            glassBackground.topAnchor.constraint(equalTo: bar.topAnchor),
            glassBackground.bottomAnchor.constraint(equalTo: bar.bottomAnchor)
        ])

        var items: [UITabBarItem] = []
        for (index, id) in tabIDs.enumerated() {
            let image = UIImage(systemName: tabSymbols[index])?.withRenderingMode(.alwaysTemplate)
            let item = UITabBarItem(title: tabTitles[index], image: image, selectedImage: image)
            item.tag = index
            item.accessibilityIdentifier = "native-tab-\(id)"
            tabItems[id] = item
            items.append(item)
        }
        bar.setItems(items, animated: false)
        bar.selectedItem = items.first

        view.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        nativeTabBar = bar
    }

    /// iOS 26 使用 UIGlassEffect；低版本 SDK/系统回退到系统磨砂，避免因为部署目标 iOS 13 直接引用新 API 而崩溃。
    private func makeGlassEffect() -> UIVisualEffect {
        if let glassType = NSClassFromString("UIGlassEffect") as? DynamicUIGlassEffect.Type {
            let dynamicGlass = glassType.init(style: 0)
            dynamicGlass.isInteractive = true
            dynamicGlass.tintColor = UIColor.systemBackground.withAlphaComponent(0.10)
            if let glass = dynamicGlass as? UIVisualEffect {
                return glass
            }
        }
        return UIBlurEffect(style: .systemChromeMaterial)
    }

    func tabBar(_ tabBar: UITabBar, didSelect item: UITabBarItem) {
        let index = max(0, min(tabIDs.count - 1, item.tag))
        let id = tabIDs[index]
        UISelectionFeedbackGenerator().selectionChanged()
        let js = "window.__vitalityNativeTab && window.__vitalityNativeTab('\(id)');"
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    private func selectTab(id rawID: String) {
        var id = rawID
        if id == "trend" || id == "escort" { id = "analysis" }
        guard let item = tabItems[id], let bar = nativeTabBar, bar.selectedItem != item else { return }
        bar.selectedItem = item
    }

    private func setChromeHidden(_ hidden: Bool) {
        guard let bar = nativeTabBar, bar.isHidden != hidden else { return }
        barHidden = hidden
        if hidden {
            UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseIn], animations: {
                bar.alpha = 0
                bar.transform = CGAffineTransform(translationX: 0, y: 46)
            }, completion: { _ in
                if self.barHidden { bar.isHidden = true }
            })
        } else {
            bar.isHidden = false
            bar.transform = CGAffineTransform(translationX: 0, y: 46)
            UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseOut], animations: {
                bar.alpha = 1
                bar.transform = .identity
            })
        }
    }

    // MARK: - WebView 状态桥
    // 用注入脚本观察 HTML 当前选中项和弹层状态；即使热更新 JS 暂时没有原生桥代码，也能完成点击与同步。

    private func installChromeBridgeScript() {
        guard !chromeConfigured, let contentController = webView?.configuration.userContentController else { return }
        chromeConfigured = true
        contentController.add(self, name: "vitalityChrome")

        let script = #"""
        (function () {
          if (window.__vitalityNativeChromeInstalled) return;
          window.__vitalityNativeChromeInstalled = true;

          var style = document.createElement('style');
          style.textContent = [
            '#tabs { display: none !important; }',
            '#app { padding-bottom: calc(92px + env(safe-area-inset-bottom)) !important; }'
          ].join('\n');
          function attachStyle() {
            if (document.documentElement) document.documentElement.appendChild(style);
            else setTimeout(attachStyle, 30);
          }
          attachStyle();

          function post(message) {
            try {
              if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.vitalityChrome) {
                window.webkit.messageHandlers.vitalityChrome.postMessage(message);
              }
            } catch (e) {}
          }

          window.__vitalityNativeTab = function (id) {
            var button = document.querySelector('#tabs [data-tab="' + id + '"]');
            if (button) {
              button.click();
              return true;
            }
            return false;
          };

          var lastTab = '';
          var lastHidden = null;
          function currentTab() {
            var selected = document.querySelector('#tabs .tab.on');
            if (selected && selected.getAttribute('data-tab')) return selected.getAttribute('data-tab');
            var any = document.querySelector('#tabs [data-tab]');
            return any ? any.getAttribute('data-tab') : 'today';
          }
          function sheetHidden() {
            var sheet = document.getElementById('sheet');
            var breathe = document.getElementById('breathe');
            var sheetOpen = !!(sheet && sheet.classList.contains('show'));
            var breatheOpen = !!(breathe && breathe.classList.contains('show'));
            return sheetOpen || breatheOpen;
          }
          function tick() {
            var tab = currentTab();
            if (tab !== lastTab) {
              lastTab = tab;
              post({ type: 'selected', tab: tab });
            }
            var hidden = sheetHidden();
            if (hidden !== lastHidden) {
              lastHidden = hidden;
              post({ type: 'chrome', hidden: hidden });
            }
          }
          setInterval(tick, 250);
          document.addEventListener('click', function () { setTimeout(tick, 40); setTimeout(tick, 260); }, true);
          setTimeout(tick, 100);
          setTimeout(tick, 800);
        })();
        """#
        let userScript = WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        contentController.addUserScript(userScript)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "vitalityChrome", let body = message.body as? [String: Any] else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let type = body["type"] as? String ?? ""
            if type == "selected", let tab = body["tab"] as? String {
                self.selectTab(id: tab)
            } else if type == "chrome", let hidden = body["hidden"] as? Bool {
                self.setChromeHidden(hidden)
            }
        }
    }
}
