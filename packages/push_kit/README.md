# push_kit

`push_kit` 是跨平台推送能力的主包，内部同时包含：

- 底层 federated plugin 能力
- 可选的 app support 接入层

它提供统一的 Dart API，让业务 app 不需要直接依赖：

- `firebase_messaging`
- `push_kit_android`
- `push_kit_ios`

## 能力范围

`push_kit` 负责统一“平台原子能力”：

- `init()`
- `isSupported()`
- `requestPermission()`
- `getToken()`
- `getPlatformInfo()`
- `onMessage`
- `onNotificationTap`
- `onTokenRefresh`
- `onError`

以及统一数据模型：

- `PushMessage`
- `PushNotification`
- `PushTapEvent`
- `PushPermissionStatus`
- `PushSupportStatus`
- `PushPlatformInfo`
- `PushCapability`

## 分层建议

推荐把接入拆成 3 层：

1. `push_kit`
   只负责推送平台能力，不写死产品策略。
2. `push_kit_support`
   负责权限申请时机、token 同步、installation 生命周期等通用接入流程。
3. `your_app`
   负责前台提示 UI、业务路由跳转、用户身份和埋点。

## 基础用法

```dart
import 'package:push_kit/push_kit.dart';

final PushKit pushKit = PushKit.instance;

await pushKit.init();
final PushPermissionStatus permission = await pushKit.requestPermission();
final PushTokenResult token = await pushKit.getToken();

pushKit.onMessage.listen((PushMessage message) {
  // Handle foreground/background message bridge.
});
```

## 推荐接法

如果你的 app 还需要：

- 自动申请权限
- token / installation 与业务后端同步
- 登录登出时统一刷新注册状态
- App 恢复前台后自动补拉 token

推荐直接在同一个 package 里额外引入 `push_kit_support.dart`。

```dart
import 'package:push_kit/push_kit.dart';
import 'package:push_kit/push_kit_support.dart';
```

`push_kit_support` 里的 `PushBackendConfig` 同时支持两种接法：

- 编译时固定配置：`PushBackendConfig.fromEnvironment(...)`
- 业务后端运行时下发：`PushBackendConfig.runtime(...)`

## 设计原则

- 底层插件不默认弹 toast
- 底层插件不默认跳业务页面
- 底层插件不直接依赖 app 的用户体系或后端协议

这样 `push_kit` 才能在多个 app 中稳定复用，而不会把某个 app 的产品决策固化成插件默认行为。
