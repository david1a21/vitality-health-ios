import UIKit
import Capacitor

/// 元气健康 iOS 桥控制器：注册 Apple 健康、AI 代理与热更新三个自定义插件。
class VitalityBridgeViewController: CAPBridgeViewController {
    override open func capacitorDidLoad() {
        super.capacitorDidLoad()
        bridge?.registerPluginInstance(AppleHealthPlugin())
        bridge?.registerPluginInstance(AiBridgePlugin())
        bridge?.registerPluginInstance(HotUpdatePlugin())
    }
}
