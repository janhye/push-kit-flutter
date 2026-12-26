# Push Kit for Flutter

`push_kit` 是一个 Flutter 推送插件，为 Android 的 Firebase Cloud Messaging（FCM）和 iOS 的 Apple Push Notification service（APNs）提供统一的 Dart API。应用可以通过它申请通知权限、获取设备推送 token，并监听消息、通知点击、token 更新和错误。

## 平台支持

建议使用 Flutter 3.44.2（附带 Dart 3.12.2），这是当前仓库使用的版本。

| 平台 | 最低系统版本 | 宿主应用配置 |
| --- | --- | --- |
| Android | Android 8.0（API 26） | 设置 `minSdk` 为 26 或更高，使用 Android SDK 36 编译。通过 `google-services.json` 和 Google Services Gradle 插件配置 Firebase，在支持 Google Play 服务的设备或模拟器上测试。华为、小米、OPPO 和 vivo 的 provider 目前是预留接口。参见 [Firebase Android 配置](https://firebase.google.com/docs/android/setup)。 |
| iOS | iOS 13 | 在 Apple Developer 中为 App ID 启用推送，并在 Xcode 的应用 target 上添加 **Push Notifications** capability。使用正确签名的真机验证 APNs token。参见 [APNs 注册指南](https://developer.apple.com/documentation/usernotifications/registering-your-app-with-apns)。 |

## 安装

在宿主应用的 `pubspec.yaml` 中从 Git 引入 `push_kit`，然后运行 `flutter pub get`。要固定依赖版本，可以将 `ref` 设为所用版本的标签或提交 SHA。

```yaml
dependencies:
  push_kit:
    git:
      url: https://github.com/janhye/push-kit-flutter.git
      ref: main
      path: packages/push_kit
```

## 账号推送

从 0.11.0 起，使用 push-kit-server 的应用只需在启动时绑定一次。先按[托管会话接入指南](packages/push_kit/docs/push_kit/managed_sessions.md)升级服务端，并完成平台配置。

```dart
import 'package:push_kit/push_kit.dart';

final push = PushKit.bind(
  session: auth.sessionChanges,
  resolve: api.resolvePushContext,
  onForegroundMessage: inbox.refresh,
  onNotificationTap: router.openNotification,
);
```

登录模块提供 `ValueListenable<PushSession>`，业务接口按发起查询的会话返回收件人和专用接入凭证。SDK 负责注册、切号、退出重试、安装迁移、令牌刷新和收件人校验。Web 上该入口自动停用。使用托管会话时无需再执行下方手动初始化。原有接入可继续使用。

## 快速开始

```dart
import 'package:flutter/widgets.dart';
import 'package:push_kit/push_kit.dart';

Future<PushTokenResult> initializePush() async {
  WidgetsFlutterBinding.ensureInitialized();
  final PushKit push = PushKit.instance;
  await push.init();
  await push.requestPermission();
  return push.getToken();
}
```

由应用决定何时调用 `initializePush()`。token 可能在初始化后才到达，读取结果时检查 `available`，并通过 `onTokenRefresh` 接收后续更新。使用 `onMessage` 处理消息，使用 `onNotificationTap` 处理点击通知后的业务跳转。可以在应用启动时订阅这些事件流，并在对应的生命周期结束时取消订阅。

客户端 API 可以独立使用。需要同步 installation 和 token、刷新登录或登出状态，或回传通知事件时，可引入 `package:push_kit/push_kit_support.dart`，并配置实现对应 App API 的推送服务端。`package:push_kit/push_kit_support_debug.dart` 提供可选的 `PushKitDebugPage`。

使用 `PushKitSupportService` 时，组件会自动迁移旧安装 ID、读取应用版本并为 APNs 注册指定环境。自建注册请求可读取 `PushTokenResult.apnsEnvironment`。升级和回滚限制见[安装 ID 和签名环境](packages/push_kit/docs/push_kit/push_kit_usage.md#步骤-4应用启动时初始化)。

## 示例与文档

- [Flutter 示例应用](packages/push_kit/example/README.md) 展示平台状态、当前 provider 和 token 是否可用。
- [应用接入指南](packages/push_kit/docs/push_kit/push_kit_usage.md) 涵盖 support 配置、生命周期和调试页。
- [服务端 App API](packages/push_kit/docs/push_backend/push_public_api.md) 描述安装注册、状态查询和通知事件接口。
- [推送联调检查清单](packages/push_kit/docs/push_backend/push_integration_checklist.md) 涵盖客户端和服务端的联调步骤。

## 仓库结构

| 包 | 职责 |
| --- | --- |
| [`push_kit`](packages/push_kit/README.md) | 应用 API、可选的服务端同步和调试页 |
| [`push_kit_android`](packages/push_kit_android/README.md) | Android FCM 实现 |
| [`push_kit_ios`](packages/push_kit_ios/README.md) | iOS APNs 实现 |
| [`push_kit_testing`](packages/push_kit_testing/README.md) | 供宿主测试使用的设备和条件写入模拟工具 |
| [`push_kit_platform_interface`](packages/push_kit_platform_interface/README.md) | 共享数据模型及平台实现约定 |

## 本地开发

在仓库根目录解析工作区依赖并运行现有测试。

```sh
flutter pub get
cd packages/push_kit
flutter test
cd ../push_kit_platform_interface
dart test
```

在 iOS 或 Android 模拟器上，可以从 `packages/push_kit/example` 运行 `flutter test integration_test/registration_test.dart -d <device-id>`。测试使用本地模拟后端。iOS 环境识别的独立测试可在 macOS 仓库根目录运行。

```sh
cd packages/push_kit_ios/ios
swiftc push_kit_ios/Sources/push_kit_ios/ApnsEnvironment.swift Tests/ApnsEnvironmentTests.swift -o /tmp/push-kit-environment-test
/tmp/push-kit-environment-test
```

欢迎通过 GitHub Issues 提交问题。如果是推送接入问题，请附上 Flutter 版本、系统版本、推送 provider 和可复现步骤，并脱敏 token 与日志。[GitHub Issues](https://github.com/janhye/push-kit-flutter/issues)

## 许可

项目代码采用 [Apache License 2.0](LICENSE)。示例应用中来自 Flutter 的模板和默认资源保留其 BSD 3-Clause 许可声明，见 [应用示例](packages/push_kit/example/THIRD_PARTY_NOTICES)、[Android 示例](packages/push_kit_android/example/THIRD_PARTY_NOTICES)和 [iOS 示例](packages/push_kit_ios/example/THIRD_PARTY_NOTICES)。
