# push_kit_platform_interface

`push_kit_platform_interface` 定义 [`push_kit`](../push_kit/README.md) 的平台实现约定，包含 `PushKitPlatform`、通道名称、错误类型，以及 `PushPlatformInfo`、`PushTokenResult`、`PushMessage` 和 `PushTapEvent` 等共享模型。

这个包供平台实现和测试使用。应用可通过 `package:push_kit/push_kit.dart` 使用这些类型。[数据模型示例](example/push_kit_platform_interface_example.dart)

本包采用 [Apache License 2.0](LICENSE)。
