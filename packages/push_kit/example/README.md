# push_kit 示例应用

示例应用展示如何初始化 `PushKit` 并查询当前平台、推送支持状态、活跃 provider 和 token 是否可用。

从仓库根目录执行以下命令，然后选择已连接的 Android 或 iOS 设备。

```sh
cd packages/push_kit/example
flutter pub get
flutter run
```

测试 FCM 或 APNs 前，请按[平台支持](../../../README.md#平台支持)配置示例应用。测试 iOS 时，在 Xcode 中为 `Runner` target 选择自己的签名团队并添加 **Push Notifications** capability。需要演示通知授权和事件订阅时，可参考[快速开始](../../../README.md#快速开始)，按应用需要调用 `requestPermission()` 并监听推送事件。
