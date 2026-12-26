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

## 使用账号推送

服务端支持条件写入后，建议使用 [PushSession 托管会话](managed_sessions.md)。只需传入账号状态和后端配置。下文的手动登录、退出和旧接口说明适用于尚未启用 `session` 的应用。

## 兼容旧接口的接入方式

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
WidgetsFlutterBinding.ensureInitialized();
AppPushService.instance.start();
```

升级时重新构建并安装 App，使 Dart 和原生插件一起更新。已有的 `await SpUtil.getInstance()` 可保留。从 0.9.0 起，组件在需要迁移时自行初始化旧存储。原有 `start()` 调用保持同步。若业务立即需要安装 ID，在 `start()` 后使用以下方式读取。

```dart
final service = AppPushService.instance;
await service.ready;
if (service.installationId.isNotEmpty) {
  // 此时可以使用已持久化的 ID。
}
```

`ready` 等待本轮初始化和首次同步尝试结束，不能用它判断服务端是否接收了推送。安装 ID 读取成功之前，`installationId` 返回空字符串。存储不可用或已损坏时，`lastError.code` 为 `push_storage_unavailable`，组件暂停依赖安装 ID 的请求。存储恢复后可再次调用 `start()`。

首次升级请使用原来的推送配置。0.8.0 的数据没有服务地址、租户和 App 信息。组件在启动时读取旧数据，保留安装 ID、安装状态及待重试的退出操作。首次迁移完成前，建议等待 `ready` 后再清空业务偏好。若目录暂时不可用，同一 Dart 隔离区的新服务实例可以接续迁移。写盘前若进程被终止，内存中的副本也会丢失。

新版本按服务地址、租户和 App 分开保存 Token 和停用状态。域名大小写、默认端口和末尾斜线的变化不产生新目标。路径、租户和 App ID 仍区分大小写。多个实例共用一个安装 ID，写入前重新读取磁盘并核对目标的版本。退出先写入本地，再请求服务端。

后续状态保存在 App 专属的非缓存目录中，iOS 排除系统备份，Android 使用 no-backup 目录。清空业务偏好、登录、退出和刷新 token 都不会重建安装 ID。卸载或清除全部应用数据仍可能产生新安装。需要退出登录时继续调用 `deactivateCurrentInstallation()`。

组件自动从 iOS 应用包或 Android 安装包读取版本号和构建号。原有 `appVersionProvider`、`buildNumberProvider` 分别优先，空白或缺失的字段使用系统值。

启动后，support 层自动处理以下操作。

- `init()`
- 首次权限申请时机
- installation 首次 `upsert`
- token 获取与刷新后的重新 `upsert`
- 冷启动时恢复与当前平台和 APNs 环境相符的快照，再同步注册状态
- App 回到前台时优先刷新 token；有可用 token 时走 `upsert`，否则走 `status`

#### 回滚到 0.8.0

新文件写入并回读成功后，旧偏好只保留迁移标记、安装 ID 和供旧版读取的安装状态。组件移除旧 Token、用户和待办字段，保留业务字段。恢复到另一台手机时，仅有迁移标记和旧偏好不会复用原设备的安装 ID。

对于只使用一个生产目标的 App，先停止新的注册操作，等待 `ready` 和退出重试完成，再执行 `await service.prepareForRollback()`。这个可选方法会补写清空偏好时丢失的兼容字段。返回 `false` 时保留新版推送组件。返回 `true` 只表示兼容字段已准备好，之后请勿再清空偏好。

旧版不区分租户、App 和 APNs 环境，也不会读取新文件中的重试操作。0.8.0 的 `handleBackendConfigReady()` 会激活已退出的安装。回滚业务代码时优先保留新版推送组件，尤其是支持 Sandbox、多目标或退出后仍会刷新配置的 App。必须使用 0.8.0 时，业务侧需在未登录时阻止该回调，并保留原生产配置。再次升级后，组件只在唯一目标、同一安装且旧版记录了退出操作时采纳旧版退出状态。

#### iOS 签名与推送环境

`PushKitSupportService` 在 `/installations/upsert` 的请求顶层自动附带 `apns_environment`。Android、无 token 注册及 `/installations/status` 不带该字段。使用组件自带同步时无需新增配置。自行调用服务端注册的 App 应同时读取 `PushTokenResult.apnsEnvironment?.name`，并确认它与 `PushPlatformInfo.apnsEnvironment` 匹配后再提交 APNs token。

| 运行方式 | 注册环境 |
| --- | --- |
| iOS 模拟器、描述文件中的 `aps-environment=development` | `sandbox` |
| `aps-environment=production`、App Store 或 TestFlight 分发 | `production` |

环境由 iOS 原生层识别，Debug 和 Release 构建模式不参与判断。使用开发包前先在服务端为同一 App 启用 Sandbox。发送测试推送时另行指定 `options.apns_environment=sandbox`，无需把发送权限放入移动端。

旧版未记录环境的 APNs 快照和其他环境的快照不会用于注册。组件会等待当前原生 token，避免提前更新旧绑定。若描述文件不可解析或 token 环境不符，检查 `lastError.code` 中的 `apns_environment_mismatch`，核对签名后重新注册。禁止通过删除环境字段重试。开发包覆盖安装正式包且保留本地数据时沿用同一个 ID，服务端按该安装最新注册的 APNs token 投递。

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

每次登录成功后请显式调用 `handleLoginStateChanged()`。若启用了 `currentUserIdProvider`，先更新当前用户。若登录时尚未拿到完整配置，收到配置后调用 `handleBackendConfigReady()` 即可继续。用户、已知服务地址、租户或 App 改变时，需要为新目标重新通知登录。仅刷新配置不会恢复已退出的安装。如果升级或切换签名后尚未取得匹配的 APNs token，组件会等待相同登录会话的正确 token 到达后再激活。应用进程重启后，恢复登录态时应再次通知组件。

这个调用会先刷新一次 token 快照，再强制走
`POST /installations/upsert`，确保 installation 重新激活时会把最新
`provider / push_token / token_status / token_updated_at` 一并带上。

### 步骤 6：登出时停用 installation

```dart
await AppPushService.instance.deactivateCurrentInstallation(
  reason: 'logout',
);
```

在清除用户和推送配置前调用并等待退出完成。退出后，手动同步、回到前台、刷新 token 和更新配置都不会自行重新激活安装。已经提交的退出操作在服务销毁后仍会继续执行。网络失败时保留目标和退出时间，使用原服务地址、租户和 App 的凭证重试，不把 Bearer 凭证写入安装文件。若存储本身不可用，组件会在当前进程保留待写入的退出操作，恢复存储后请重试。退出尚未送达后端时，服务端仍可能投递消息。

若地址缺失，组件仅在能够确定原目标时补发退出。收到 `push_target_unresolved` 时，恢复原租户、App 和服务地址后重新调用退出。收到 `push_deactivate_unconfirmed` 时，服务端没有确认停用，请检查当前用户和设备时间。本地继续停用，保留原退出时间供重试，直到确认停用或后续显式登录的注册被接受。

业务接入时请区分两种停用原因。

- 退出登录时 `reason` 必须使用 `logout`
- 仅在当前 token 已失效时使用 `token_invalid`。组件会阻止该 token 再次注册，保留登录状态。拿到新 token 后即可重新注册，无需重新登录。

#### 通知回执与切换账号

组件在私有文件中保存最近 128 条通知的渠道、消息 ID、目标和用户对应关系，不保存通知正文或原始载荷。点击旧通知时，目标或用户不匹配就跳过回传。只有单一来源时，才允许回传未见过的点击事件。多个 App 仍处于活跃状态或多实例监听不同目标时，无法确认归属的送达和点击事件也会跳过。切换过目标或用户的设备可能少统计部分仅有点击事件的后台通知。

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
