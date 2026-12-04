# push_kit_android

`push_kit_android` 是 [`push_kit`](../push_kit/README.md) 的 Android 实现，通过 Firebase Cloud Messaging（FCM）处理设备 token、消息和通知点击。Flutter 会自动注册这个实现。

宿主应用需要 Android API 26 或更高版本、Google Play 服务和 Firebase 配置。华为、小米、OPPO 和 vivo 的 provider 目前是预留接口。参见[宿主应用配置](../../README.md#平台支持)。

本包采用 [Apache License 2.0](LICENSE)。
