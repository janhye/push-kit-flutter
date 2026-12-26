# 使用 PushSession 管理账号推送

从 0.10.0 起，一个 App 可以用一份账号状态驱动注册、切号、退出、令牌刷新和回执。先升级 push-kit-server 的数据库到 000018，并更新投递 Worker 和全部 API 节点。确认三个条件接口均可用后再启用。只更新 Flutter 依赖不会改变旧接入的请求路径。

## 0.11.0 最小接入

在 Flutter 绑定初始化后创建一个 `PushBinding`，保留到应用结束。业务网络层接收调用时的会话，返回其可信的收件人和推送配置。可选的两个回调只处理业务界面。使用这个入口时请移除其他注册、令牌刷新、生命周期重试、退出和原始消息监听。

```dart
import 'package:push_kit/push_kit.dart';

final push = PushKit.bind(
  session: auth.sessionChanges,
  resolve: api.resolvePushContext,
  onForegroundMessage: inbox.refresh,
  onNotificationTap: router.openNotification,
);
```

### 业务会话

可以直接提供 `ValueListenable<PushSession>`。现有登录模块若实现 `Listenable`，也可用下面的映射。普通资料修改不会触发重绑。请在清除旧凭证或等待网络请求前同步更新登录状态。

```dart
final sessionChanges = PushSession.watch(auth, () {
  if (auth.restoring) return const PushSession.restoring();
  if (!auth.signedIn) return const PushSession.signedOut();
  final id = auth.verifiedUserId;
  return id == null
      ? PushSession.authenticated(loginId: auth.loginId)
      : PushSession.user(id, loginId: auth.loginId);
});
```

- `restoring()` 表示尚不确定是否已登录，只暂停展示。确认退出、凭证失效时立即发出 `signedOut()`。业务流程无需等待推送请求。销毁服务时调用 `push.dispose()`，这不会执行退出。
- `authenticated` 表示业务登录已确认，但推送收件人需异步查询。必须提供非空、非敏感的 `loginId`。每次登录、切号或环境切换都要改变该标识，同一登录在重启和刷新业务凭证时保持标识。不要提交令牌。已知身份可使用 `user`。
- 同一时刻只保留一个绑定。SDK 合并身份恢复请求，超时、回到前台和失败重试由 SDK 管理。明确的旧退出可在新身份查询失败时继续处理。已失效的查询只能为同一安装、旧目标和原收件人补办退出。

### 配置查询

下面的 `fetchPushConfig` 表示应用已有的接口。将请求固定到发起时的会话，防止中途换号后重试到新账号。只传入推送配置的 data 部分。

```dart
Future<PushContext?> resolvePushContext(PushSession session) async {
  final data = await fetchPushConfig(session);
  return PushContext.fromIngest(data, userId: session.userId);
}
```

| 业务结果 | 返回值 |
| --- | --- |
| 已核实的个人推送 | `PushContext.fromIngest(data, userId: session.userId)`。优先读取响应的 `user_id`，与已知 ID 冲突时暂停。旧接口可用已核实的资料 ID 补齐 |
| 明确允许公共通知 | 使用 `PushSession.anonymous()` 或可解析公共身份的 `authenticated`，仅在确认接口约定后设置 `allowAnonymous: true` |
| 后端明确停用 | `const PushContext.disabled()`，立即关闭展示并安排解绑。仅在接口明确约定时把空 data 映射为停用 |
| 离线、超时、尚无可信身份 | 返回 `null` 或抛出异常，SDK 暂停展示并重试，不会推断为公共通知 |

`bind` 可选的 `backendClient` 供自定义网络请求或测试使用。它自带的地址和 Key 不参与原安装认领，也不作为退出时的备用凭证。

配置需要 HTTPS 的 `base_url`、`tenant_id`、`app_id` 和应用专用的 `ingest_token`（也兼容旧的 `bearer_token`）。`bind` 默认将专用 `push:ingest` Key 按安装和目标保存在系统安全存储中，以便跨重启完成退出。禁止传入业务登录令牌或发送密钥。设置 `retainIngestKey: false` 会失去跨进程补办退出所需的持久凭证。配置轮换或重新启用推送时可调用 `push.refresh()`。测试可等待 `push.ready` 查看 `lastError` 和 `hasPendingLogout`，首次尝试结束不代表离线退出已获服务端确认。

### 可选展示与升级

- 传入 `navigatorKey` 可在 Android 显示前台横幅。点击仍需通过当前会话校验。切号时 SDK 仅移除自己的横幅。进入收件箱时也可调用 `push.dismissBanner()` 单独关闭它。自定义界面可使用 `PushMessageFormatter.foregroundContent`。异步业务跳转前请再次确认登录和资源访问权限。Web 上 `bind` 不订阅会话、不访问设备存储、不发请求。
- 0.10 托管安装继续使用已有记录。0.7、0.8 等缺少目标信息的安装可在绑定前调用 `await PushLegacyInstallation.capture()` 读取不含令牌的旧版快照。使用已有的 `installationIdPrefix`，在 `migration: PushMigration(...)` 中按需提供下面的证明。无法核实的记录继续保留。
- 若 0.9 安装留下缺少地址的退出任务，已知原环境的应用可在 `PushMigration(originalBackend: ...)` 传入已核实的 HTTPS 原配置和专用接入凭证。SDK 在启动时固定该值，登录前即可补办匹配的旧退出。无法提供时，保留记录直到已核实原环境的条件登录成功。请勿将当前测试环境用作跨环境兜底。
- `canAdopt` 仅在业务接口能代表原安装的地址、租户、应用和环境时返回 true。`canAdoptPublic` 另需确认旧记录属于公共通知且没有私有待办。两者均默认关闭。每次验证都应依据当时的环境返回结果。切换至其他环境时返回 false，避免错误接管原安装。对于同一登录，SDK 也会检查已记录的个人收件人，拒绝冲突资料。
- `loadBindings: loadPushAccountV1` 可导入下述公用格式。私有加密格式通过 `loadBindings` 读取，原记录只在 `onImported` 中清理。`bind` 对已知目标的退出记录独立重试。即使日志只有一个目标，也不会据此合并缺少地址的旧偏好。后者等到业务配置和迁移策略共同确认原环境后再处理。只有历史业务明确将设备错误码用作登录过期时，才在 `businessExpiryReasons` 指定相应原因。此映射只用于首次导入旧偏好。
- [push_kit_testing](../../../push_kit_testing/README.md) 提供可复用的离线设备和服务端模拟。发布前仍需检查下方的系统展示限制。

## 0.10.0 托管服务兼容接入

应用启动时创建一次服务。`PushKitSupportConfig` 也支持上面的 `migration` 参数。若同时指定 `loadLegacyBindings`，优先使用该读取方法。导入日志需要 `retainIngestKey: true`。将登录模块已有的状态映射为 `PushSession`，保持服务存活到应用退出。下面的 `load` 由业务后端配置接口提供。它返回包含 baseUrl、tenantId、appId 和推送专用 Bearer 的 `PushBackendConfig`。

```dart
import 'package:flutter/widgets.dart';
import 'package:push_kit/push_kit_support.dart';

final account = ValueNotifier<PushSession>(const PushSession.restoring());

PushKitSupportService startPush(
  Future<PushBackendConfig?> Function(PushSession) load,
) {
  WidgetsFlutterBinding.ensureInitialized();
  return PushKitSupportService(
    config: PushKitSupportConfig(
      session: account,
      loadBackend: load,
      retainIngestKey: true,
      onForegroundMessage: (message) {
        // 刷新当前账号的站内消息。
      },
      onNotificationTap: (tap) {
        // 用当前账号权限加载通知所指的业务对象。
      },
    ),
  )..start();
}
```

只在 `load` 返回本应用专用的 `push:ingest` Key 时启用 `retainIngestKey`。禁止在这里传入登录令牌或发送密钥。默认值为 false，SDK 只在当前进程内保留退出所需的凭证。启用后使用独立命名空间的系统安全存储，按安装、后端地址、租户和应用隔离。确认退出后删除对应记录。安全存储不可用时请关注 `push_key_storage_unavailable` 事件，保留原始配置直至退出成功。

如果推送地址和 Key 固定，可以将 `loadBackend` 换为 `backendClient: PushBackendClient(config: backend)`。使用动态配置时，SDK 在活动会话下调用 `loadBackend`。一次同步最多等配置 10 秒。请求超时后，如果会话未变且没有发起新的配置请求，迟到的结果仍可完成注册。旧会话的加载结果不能用于注册。若退出或跨目标切号时尚缺凭证，迟到的结果只可补办目标、安装和原账号均匹配的待退出操作。注册鉴权失败时自动刷新一次。业务侧也可以在配置轮换后调用 `await push.handleBackendConfigReady()`。只提供 `loadBackend` 时，已退出的用户不会为了读取配置而重新登录。

| 业务事件 | 写入 account.value |
| --- | --- |
| 本地身份尚未恢复 | `const PushSession.restoring()` |
| 恢复有效会话、登录或切换账号 | `PushSession.user(userId, loginId: sessionId)` |
| 主动退出、会话过期或恢复完成后确认未登录 | `const PushSession.signedOut()` |
| 明确允许匿名设备推送 | `const PushSession.anonymous()` |

`userId` 必须是与业务后端发推时完全一致的非空 ID。SDK 会区分首尾空格和不同 Unicode 编码。可选的 `loginId` 使用每次登录生成、在重启后沿用的非敏感会话标识。请勿使用凭证。切换时先更新 `account.value`，再清除业务缓存和界面。无需额外调用登录或停用方法。一个安装只使用一个托管服务，目的地发生变化时会尝试退出原目标。

```dart
Future<bool> signOutPush(PushKitSupportService push) async {
  account.value = const PushSession.signedOut();
  await push.ready;
  return !push.hasPendingLogout && push.lastError == null;
}
```

`ready` 等待最近一次同步尝试。离线退出立即关闭本地展示并落盘，网络不通或服务未确认时仍保留请求。SDK 会退避重试，在恢复前台或下次启动后继续处理。业务登录退出流程无需等待网络。若要销毁服务或清理推送配置，请先等待本次尝试并检查 `hasPendingLogout` 和 `lastError`。没有可用凭证时，服务端无法确认退出。恢复原目标配置后重试。

首次注册超时后退出，SDK 不再重发登录。若停用返回 404，会保留退出意图，等待首次注册的结果或后续重试。仅在首次请求明确被服务端拒绝或回滚、且不存在更早的未确认写入时，才可排除本次注册。无法确定结果时 `hasPendingLogout` 可能持续为真，下一次登录仍可以直接提交新的条件注册。

## 旧安装迁移

- 保持原包名、安装目录、租户、应用和后端地址。SDK 复用 0.9 的私有安装记录，并从 0.8 偏好设置接管安装 ID、旧账号和待退出状态。没有环境标记的 APNs 缓存需等系统重新返回匹配环境的令牌。旧安装缺少绑定版本时，最后一次登录可能已在服务端生效而本地没有收到回执。若此时无法用有效令牌确认当前账号，SDK 会先尝试条件停用这台安装的旧绑定，拿到有效令牌后自动重绑。期间可能暂时收不到推送。
- 旧安装若只记录了账号和安装 ID，或有地址不完整的待退出记录，迁移时需要明确原目标。使用 `PushKit.bind` 时通过 `migration.originalBackend` 指定原地址、租户、应用和专用接入凭证。直接使用 `PushKitSupportConfig` 的 App 也可通过该参数指定原目标。旧版 `loadBackend` 接入若未指定这一参数，仍沿用原 `backendClient` 的配置。如果仍在使用原目标，Key 可由 `loadBackend` 获取。换地址时需要原目标的 Key。也可先在旧接入下完成清理。动态返回的新地址无法证明旧绑定的来源。SDK 保留未归属的记录，阻止无法核实的展示、点击和回执。`restoring()` 期间若只有旧账号和安装 ID，SDK 等待业务会话恢复，此时 `lastError` 可以为空。存在待处理的退出或令牌失效任务且无法确认原目标时，SDK 会提示 `push_target_unresolved`。
- 旧版使用动态配置、且业务接口有权接管本应用原安装时，可以设置 `migrateAuthenticatedInstallation: true`。原用户自己的鉴权配置可在退出时补办清理。无法归属的旧账号不会交给新账号的接口，只有成功确认当前安装的新登录后才接管无地址记录。不同环境共用包名时，要由业务侧确认环境归属，不能根据相同的用户 ID 判断目标。推送专用配置可用 `PushBackendConfig.fromIngest(data)` 解析，仅接受 HTTPS 和完整的租户、应用、接入凭证。
- 旧 App 另存的退出队列可用 `loadLegacyBindings` 导入。启用 `retainIngestKey`，按传入的安装 ID 读取，返回 `PushLegacyBindings`。每条记录必须有可验证的原地址、原租户和应用、原安装 ID、账号及专用接入凭证。退出记录还要带最初的 `logoutAt`。同一目标轮换过的凭证可分条传入。仅在 `onImported` 中清除已导入的对应记录。读取和清除都要允许重试，无法证明来源的记录应保留在原处。旧版使用 `push_logout` 安全存储和 `push.account.v1.<安装 ID>` 格式的 App 可直接从 `package:push_kit/push_kit_migration.dart` 导入 `loadPushAccountV1`。不要同时运行两套注册逻辑。
- 启用前确认服务会为账号消息写入 `recipient_user_id`。缺失收件人的旧通知不会触发托管登录用户的展示、跳转或回执。恢复会话后可从业务后端拉取未读列表。SDK 只在显式匿名模式下接受无收件人消息。业务字段 `user_id` 和 `target_user_id` 无法代替 `recipient_user_id`。
- 收件人 ID 只在一个应用内有意义。服务端当前没有给通知添加可信的租户和应用标识。同一安装使用过多个目标，而目标间的收件人 ID 相同或无法核实时，SDK 会阻止这类通知的展示、跳转和回执。存在多个历史目标时，匿名模式也会拦截无收件人消息。建议不同业务使用全局唯一的账号标识。
- 更新后重新构建两个原生平台。若需回滚到 0.8，按[升级和回滚说明](push_kit_usage.md)检查镜像。存在待退出或未确认的写入时不要回滚。按要求回滚到 0.8 后又升级时，SDK 会核对唯一的原推送目标和安装 ID，重新处理回滚期间产生的登录和待退出记录。

## 展示和投递边界

托管服务会核对 APNs 顶层、FCM data 和点击载荷里的收件人，拒绝冲突、无效或不匹配的消息。通过上面的回调处理业务逻辑。直接订阅 `PushKit.instance` 的原始流会绕过 Dart 层会话检查。异步回调结束前需再次确认当前账号，并在退出时清除 App 自己的横幅、弹窗和导航状态。

切号或退出时插件尝试移除已展示的远端推送。Android 清理 SDK 通道和可识别的 FCM 通知。iOS 清理远端通知，保留本地提醒。设备离线时服务端绑定可能仍有效。已提交给 APNs 或由 FCM 自动展示的后台通知可以绕过客户端回调，也无法撤回。涉及隐私时请使用通用文案，由 App 登录后读取具体内容。发布前用两台真机分别验证前台、后台、进程终止、离线退出和冷启动点击。

[条件写入和重试约定](../push_backend/push_public_api.md#条件写入)
