# push_kit_ios

`push_kit_ios` 是 [`push_kit`](../push_kit/README.md) 的 iOS 实现，通过 APNs 获取设备 token，并将消息和通知点击事件传给 Flutter。Flutter 会自动注册这个实现。

最低系统版本为 iOS 13。包内提供 Swift Package Manager 和 CocoaPods 配置。接收推送前，请为宿主应用配置签名并开启 **Push Notifications** capability，参见[宿主应用配置](../../README.md#平台支持)。

模拟器使用 Sandbox。真机读取内嵌描述文件的 `Entitlements.aps-environment`，按 [Apple 的环境定义](https://developer.apple.com/documentation/bundleresources/entitlements/aps-environment) 映射。普通商店分发包[没有内嵌描述文件](https://developer.apple.com/documentation/technotes/tn3125-inside-code-signing-provisioning-profiles)，按生产环境处理。文件存在但无法解析时返回未知环境。环境识别只用于路由，不能用来验证应用身份。

本包采用 [Apache License 2.0](LICENSE)。
