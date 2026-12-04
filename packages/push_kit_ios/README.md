# push_kit_ios

`push_kit_ios` 是 [`push_kit`](../push_kit/README.md) 的 iOS 实现，通过 APNs 获取设备 token，并将消息和通知点击事件传给 Flutter。Flutter 会自动注册这个实现。

最低系统版本为 iOS 13。包内提供 Swift Package Manager 和 CocoaPods 配置。接收推送前，请为宿主应用配置签名并开启 **Push Notifications** capability，参见[宿主应用配置](../../README.md#平台支持)。

本包采用 [Apache License 2.0](LICENSE)。
