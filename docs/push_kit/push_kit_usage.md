# push_kit 接入指南

这份文档给其他 app 接入当前仓库的推送能力时使用。

当前推荐形态是：

- 只依赖一个 package：`push_kit`
- 按需引入两个入口：
  `push_kit.dart` 负责底层推送能力
  `push_kit_support.dart` 负责通用接入流程

## 先理解分层

### 1. `push_kit`

底层 federated plugin，统一平台能力：

- 权限申请
- token 获取
- 消息流
- 点击流
- 平台状态查询

### 2. `push_kit_support`

同一个 `push_kit` package 里的 support 入口，统一通用流程：

- 首次启动自动申请权限
- App 恢复前台后刷新状态
- installation / token 与后端同步
- 登录登出时刷新注册状态
- 前台消息转交给 app 自己处理

### 3. app 自己的 service

建议每个 app 保留一个很薄的封装，只做：

- 提供当前用户 id
- 提供版本号 / build number
- 配置后端地址
- 决定前台消息怎么展示

## 推荐接入方式

### 步骤 1：依赖 package

```yaml
dependencies:
  push_kit: ^0.1.0
```

如果你只想拿到底层 token、消息流、点击流，也只需要这一个依赖。

### 步骤 2：创建 app 自己的 PushService

```dart
import 'dart:io';

import 'package:push_kit/push_kit.dart';
import 'package:push_kit/push_kit_support.dart';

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
          currentUserIdProvider: () => Session.currentUserId,
          appVersionProvider: () => AppInfo.version,
          buildNumberProvider: () => AppInfo.buildNumber,
          onForegroundMessage: (PushMessage message) {
            if (!Platform.isAndroid) {
              return;
            }
            final String? text =
                PushMessageFormatter.foregroundSummary(message);
            if (text != null) {
              AppToast.show(text);
            }
          },
        ),
      );

  static final AppPushService instance = AppPushService._();
}
```

这里的职责建议继续保持很薄：

- `PushKitAppSupportService` 负责权限、token、installation、事件回传
- app 自己的 `AppPushService` 只负责组装配置和承接业务钩子

### 步骤 3：应用启动时初始化

```dart
await SpUtil.getInstance();
AppPushService.instance.start();
```

### 步骤 4：登录后同步

```dart
await AppPushService.instance.handleLoginStateChanged(
  reason: 'user_login',
);
```

### 步骤 5：登出时反注册

```dart
await AppPushService.instance.deactivateCurrentInstallation(
  reason: 'logout',
);
```

## 当前 `cdessert_app` 的做法

`cdessert_app` 已经按上面方式收口：

- 通用逻辑现在建议放在 `packages/push_kit/lib/support`
- app 自己的薄封装在 [push_kit_service.dart](/Users/tan/Projects/cdessert/apps/cdessert_app/lib/services/push_kit_service.dart)

它的 app 侧配置包括：

- installation id 前缀：`cdessert`
- 默认后端地址：`http://192.168.100.99:8080`
- 当前登录用户来自 `UtilManager.userInfo`
- Android 前台消息使用 `EasyLoading.showToast(...)`

## 哪些逻辑不要直接塞进 `push_kit.dart`

- 自动弹 toast
- 跳转消息详情页
- 调用业务后端 installation 接口
- 读取具体 app 的登录态
- 绑定具体文案、多语言、埋点

这些应该放在 `push_kit_support.dart` 对应的 support 层或 app 本身。

## 什么时候只用 `push_kit`

如果你的 app：

- 不需要统一后端同步
- 自己有独立的 token 注册流程
- 想完全自定义权限申请和前台提示

那就直接依赖 `push_kit`，只 import `push_kit.dart`，不要引入 `push_kit_support.dart`。
