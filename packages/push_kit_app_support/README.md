# push_kit_app_support

`push_kit_app_support` 是 `push_kit` 的二层接入包，用来承接“多个 app 都会重复写，但不适合塞进底层插件默认行为”的逻辑。

它主要解决：

- 首次启动自动申请通知权限
- App 回到前台后刷新权限和 token
- 推送 token / installation 与业务后端同步
- 前台消息交给 app 自己决定怎么展示
- 统一维护事件日志、同步状态和本地 installation 标识

## 分层建议

- `push_kit`：
  平台能力层。只负责权限、token、消息流、点击流等原子能力。
- `push_kit_app_support`：
  通用接入层。负责生命周期协调、注册同步、默认接入流程。
- `your_app`：
  业务体验层。负责用户身份、前台提示 UI、通知点击跳转。

## 快速接入

1. 把 package 加入 workspace 或依赖：

```yaml
dependencies:
  push_kit: ^0.1.0
  push_kit_app_support: ^0.1.0
```

2. 在 app 内创建一个薄封装 service：

```dart
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:push_kit/push_kit.dart';
import 'package:push_kit_app_support/push_kit_app_support.dart';

class AppPushService extends PushKitAppSupportService {
  AppPushService._()
    : super(
        config: PushKitAppSupportConfig(
          backendClient: PushBackendClient(
            config: PushBackendConfig.fromEnvironment(
              fallbackAppId: 'com.example.app',
              defaultBaseUrl: 'https://push.example.com',
            ),
          ),
          installationIdPrefix: 'example-app',
          currentUserIdProvider: () => CurrentSession.userId,
          appVersionProvider: () => AppInfo.version,
          buildNumberProvider: () => AppInfo.buildNumber,
          onForegroundMessage: (PushMessage message) {
            if (!Platform.isAndroid) {
              return;
            }
            final String? text =
                PushMessageFormatter.foregroundSummary(message);
            if (text == null) {
              return;
            }
            AppToast.show(text);
          },
        ),
      );

  static final AppPushService instance = AppPushService._();
}
```

3. 在 app 启动后初始化：

```dart
await SpUtil.getInstance();
AppPushService.instance.start();
```

4. 在登录态变化时同步：

```dart
await AppPushService.instance.handleLoginStateChanged(
  reason: 'user_login',
);
```

5. 在登出时反注册：

```dart
await AppPushService.instance.deactivateCurrentInstallation(
  reason: 'logout',
);
```

## 配置项说明

- `backendClient`：
  业务推送后端 client，负责 installation / event 同步。
- `currentUserIdProvider`：
  返回当前登录用户 id；未登录时返回 `null`。
- `appVersionProvider` / `buildNumberProvider`：
  用于注册上报。
- `installationIdPrefix`：
  用于生成本地 installation id，建议每个 app 设置不同前缀。
- `onForegroundMessage`：
  前台消息回调。是否 toast、banner、静默刷新由 app 决定。
- `autoRequestPermission`：
  是否在首次 `notDetermined` 时自动申请通知权限。默认 `true`。
- `autoRefreshTokenOnResume`：
  从系统设置返回 app 时是否自动补拉 token。默认 `true`。

## 适合放在这个 package 的逻辑

- 权限申请时机策略
- token 补拉和注册重试
- installation 生命周期同步
- 前台消息分发 hook

## 不建议默认写死在这个 package 的逻辑

- 直接弹 toast / banner
- 点击通知跳具体业务页
- 依赖具体 app 的用户模型、路由、文案或埋点

