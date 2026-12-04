# push_kit 接入指南

这份文档给其他 app 接入当前仓库的推送能力时使用。

当前推荐形态是：

- 只依赖一个 package：`push_kit`
- 按需引入三个入口：
  `push_kit.dart` 负责底层推送能力
  `push_kit_support.dart` 负责通用接入流程
  `push_kit_support_debug.dart` 负责通用调试页面
- `push_kit_support` 默认对接的是最新 scoped App 接口：
  `/v1/tenants/:tenant_id/apps/:app_id/*`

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
- installation / token 与 Push Service App API 同步
- 登录登出时刷新注册状态
- 前台消息转交给 app 自己处理
- 收到通知后自动上报 `events/delivered`
- 用户点击通知后自动上报 `events/open`

### 3. `push_kit_support_debug`

同一个 `push_kit` package 里的可选调试入口，提供现成的
`PushKitDebugPage`，方便排查：

- 当前 permission / token / provider 状态
- installation / sync 状态
- scoped backend 配置是否就绪
- tenantId / appId / baseUrl
- 最近错误和事件日志

### 4. app 自己的 service

建议每个 app 保留一个很薄的封装，只做：

- 提供当前用户 id
- 提供版本号 / build number
- 配置 Push Service 的 `base_url / tenant_id / app_id / ingest token`
- 决定前台消息怎么展示

## 推荐接入方式

### 步骤 1：依赖 package

[按仓库说明添加 Git 依赖](../../../../README.md#安装)，并完成[宿主应用的平台配置](../../../../README.md#平台支持)。

只需要设备 token、消息流和点击流的应用可以直接使用[快速开始](../../../../README.md#快速开始)。以下步骤适用于需要对接 Push Service App API 的应用。

### 步骤 2：先准备 Push Service App 侧配置

`push_kit_support` 对接的是 App 侧 ingest 接口，所以至少要拿到：

- `base_url`
- `tenant_id`
- `app_id`
- Bearer Token
  该 token 需要具备 `push:ingest`

如果你用编译时注入，支持以下 `dart-define`：

```text
PUSH_SERVICE_BASE_URL
PUSH_SERVICE_TENANT_ID
PUSH_SERVICE_APP_ID
PUSH_SERVICE_INGEST_TOKEN
```

### 步骤 3：创建 app 自己的 PushService

如果你的 `base_url / tenant_id / app_id / ingest token` 是编译时固定值，可以继续用 `PushBackendConfig.fromEnvironment(...)`：

```dart
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:push_kit/push_kit.dart';
import 'package:push_kit/push_kit_support.dart';

class AppPushService extends PushKitSupportService {
  AppPushService._()
    : super(
        config: PushKitSupportConfig(
          backendClient: PushBackendClient(
            config: PushBackendConfig.fromEnvironment(
              fallbackTenantId: 'tenant-demo',
              fallbackAppId: 'com.example.app',
              defaultBaseUrl: 'https://push.example.com',
              defaultBearerToken: 'replace-with-ingest-token',
            ),
            enableLogging: kDebugMode,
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

如果这些参数要由业务后端在运行时下发，推荐改成 provider 方式：

```dart
class PushServiceAuthStore {
  String? baseUrl;
  String? tenantId;
  String? appId;
  String? ingestToken;
  bool enablePushApiLog = false;
}

class AppPushService extends PushKitSupportService {
  AppPushService._(PushServiceAuthStore authStore)
    : _authStore = authStore,
      super(
        config: PushKitSupportConfig(
          backendClient: PushBackendClient(
            config: PushBackendConfig.runtime(
              baseUrlProvider: () => authStore.baseUrl,
              tenantIdProvider: () => authStore.tenantId,
              appIdProvider: () => authStore.appId,
              bearerTokenProvider: () => authStore.ingestToken,
            ),
            loggingEnabledProvider: () => authStore.enablePushApiLog,
          ),
        ),
      );

  final PushServiceAuthStore _authStore;

  static final PushServiceAuthStore _store = PushServiceAuthStore();
  static final AppPushService instance = AppPushService._(_store);

  Future<void> applyBackendConfig(PushServiceAuth config) async {
    _store.baseUrl = config.baseUrl;
    _store.tenantId = config.tenantId;
    _store.appId = config.appId;
    _store.ingestToken = config.ingestToken;
    await handleBackendConfigReady(reason: 'biz_backend_config_loaded');
  }
}
```

这套写法适合：

- App 可以先启动推送能力
- 业务登录或接口返回后再下发 push 配置
- 配置更新后补一次 pending deactivate 和 registration 同步

如果 service 已经先 `start()` 了，但配置还没回来，support 层会先 defer 掉相关接口请求；等配置写入后调用一次 `handleBackendConfigReady()` 即可补同步。

这里的职责建议继续保持很薄：

- `PushKitSupportService` 负责权限、token、installation 生命周期、事件回传
- app 自己的 `AppPushService` 只负责组装配置和承接业务钩子

注意：

- `push_kit_support` 会自动拼接 scoped 路径：
  `/v1/tenants/:tenant_id/apps/:app_id`
- 这些 scoped 请求体里不会再传 `app_id`
- 如果没有配置 ingest token，请求会在客户端直接失败
- 真实环境更推荐通过 `dart-define` 或运行时安全配置提供 token，不要把真实密钥硬编码进仓库

### 步骤 4：应用启动时初始化

```dart
await SpUtil.getInstance();
AppPushService.instance.start();
```

`start()` 之后，support 层会自动处理：

- `init()`
- 首次权限申请时机
- installation 首次 `upsert`
- token 获取与刷新后的重新 `upsert`
- 冷启动时优先恢复本地 token 快照，再补一次 registration 同步
- App 回到前台时优先刷新 token；有可用 token 时走 `upsert`，否则走 `status`

### 步骤 4.1：按需挂一个通用调试页

如果你想快速查看 support 层当前状态，可以直接使用包内的
`PushKitDebugPage`：

```dart
import 'package:push_kit/push_kit_support_debug.dart';

Navigator.of(context).push(
  MaterialPageRoute<void>(
    builder: (BuildContext context) => PushKitDebugPage(
      service: AppPushService.instance,
    ),
  ),
);
```

默认会展示：

- `tenantId`
- `appId`
- `baseUrl`
- `installationId`
- permission / provider / token 状态
- 最近一次 sync 结果和 event log

说明：

- `PushKitDebugPage` 依赖的是 `PushKitSupportService`，不直接依赖 app 自己的业务单例类型
- 页面默认会在 `initState()` 里调用一次 `service.start()`
- token 默认按脱敏形式展示；如需明文可传 `showSensitiveValues: true`

### 步骤 5：登录后同步

```dart
await AppPushService.instance.handleLoginStateChanged(
  reason: 'user_login',
);
```

适用场景：

- 登录成功
- 切换账号
- 当前 `user_id` 发生变化

这个调用会先刷新一次 token 快照，再强制走
`POST /installations/upsert`，确保 installation 重新激活时会把最新
`provider / push_token / token_status / token_updated_at` 一并带上。

### 步骤 6：登出时停用 installation

```dart
await AppPushService.instance.deactivateCurrentInstallation(
  reason: 'logout',
);
```

这里要和后端文档保持一致：

- 退出登录时 `reason` 必须使用 `logout`
- token 失效场景才使用 `token_invalid`

## `push_kit_support` 负责哪些后端接口

当前 support 层只覆盖 App 侧这 5 类接口：

- `POST /installations/upsert`
- `POST /installations/status`
- `POST /installations/deactivate`
- `POST /events/delivered`
- `POST /events/open`

它不负责业务后端的消息发送与查询接口：

- `POST /messages`
- `GET /messages/:message_id`
- `GET /deliveries/:delivery_id`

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
