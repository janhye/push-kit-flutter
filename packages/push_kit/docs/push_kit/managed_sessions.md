# 使用 PushSession 管理账号推送

从 0.10.0 起，一个 App 可以用一份账号状态驱动注册、切号、退出、令牌刷新和回执。先升级 push-kit-server 的数据库到 000018，并更新投递 Worker 和全部 API 节点。确认三个条件接口均可用后再启用。只更新 Flutter 依赖不会改变旧接入的请求路径。

## 最小接入

应用启动时创建一次服务。将登录模块已有的状态映射为 `PushSession`，保持服务存活到应用退出。下面的 `load` 由业务后端配置接口提供。它返回包含 baseUrl、tenantId、appId 和推送专用 Bearer 的 `PushBackendConfig`。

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
- 旧安装若只记录了账号和安装 ID，或有地址不完整的待退出记录，迁移时需要明确原目标。使用 `loadBackend` 的 App 请同时传入指向原地址、租户和应用的 `backendClient`。如果仍在使用原目标，Key 可由 `loadBackend` 获取。换地址时需要原目标的 Key。也可先在旧接入下完成清理。动态返回的新地址无法证明旧绑定的来源。未归属记录会继续保留，`lastError` 提示 `push_target_unresolved`，期间阻止无法核实的展示、点击和回执。
- 旧版使用动态配置、且业务接口有权接管本应用原安装时，可以设置 `migrateAuthenticatedInstallation: true`。原用户自己的鉴权配置可在退出时补办清理。无法归属的旧账号不会交给新账号的接口，只有成功确认当前安装的新登录后才接管无地址记录。不同环境共用包名时，要由业务侧确认环境归属，不能根据相同的用户 ID 判断目标。推送专用配置可用 `PushBackendConfig.fromIngest(data)` 解析，仅接受 HTTPS 和完整的租户、应用、接入凭证。
- 旧 App 另存的退出队列可用 `loadLegacyBindings` 导入。启用 `retainIngestKey`，按传入的安装 ID 读取，返回 `PushLegacyBindings`。每条记录必须有可验证的原地址、原租户和应用、原安装 ID、账号及专用接入凭证。退出记录还要带最初的 `logoutAt`。同一目标轮换过的凭证可分条传入。仅在 `onImported` 中清除已导入的对应记录。读取和清除都要允许重试，无法证明来源的记录应保留在原处。旧版使用 `push_logout` 安全存储和 `push.account.v1.<安装 ID>` 格式的 App 可直接从 `package:push_kit/push_kit_migration.dart` 导入 `loadPushAccountV1`。不要同时运行两套注册逻辑。
- 启用前确认服务会为账号消息写入 `recipient_user_id`。缺失收件人的旧通知不会触发托管登录用户的展示、跳转或回执。恢复会话后可从业务后端拉取未读列表。SDK 只在显式匿名模式下接受无收件人消息。业务字段 `user_id` 和 `target_user_id` 无法代替 `recipient_user_id`。
- 收件人 ID 只在一个应用内有意义。服务端当前没有给通知添加可信的租户和应用标识。同一安装使用过多个目标，而目标间的收件人 ID 相同或无法核实时，SDK 会阻止这类通知的展示、跳转和回执。存在多个历史目标时，匿名模式也会拦截无收件人消息。建议不同业务使用全局唯一的账号标识。
- 更新后重新构建两个原生平台。若需回滚到 0.8，按[升级和回滚说明](push_kit_usage.md)检查镜像。存在待退出或未确认的写入时不要回滚。按要求回滚到 0.8 后又升级时，SDK 会核对唯一的原推送目标和安装 ID，重新处理回滚期间产生的登录和待退出记录。

## 展示和投递边界

托管服务会核对 APNs 顶层、FCM data 和点击载荷里的收件人，拒绝冲突、无效或不匹配的消息。通过上面的回调处理业务逻辑。直接订阅 `PushKit.instance` 的原始流会绕过 Dart 层会话检查。异步回调结束前需再次确认当前账号，并在退出时清除 App 自己的横幅、弹窗和导航状态。

切号或退出时插件尝试移除已展示的远端推送。Android 清理 SDK 通道和可识别的 FCM 通知。iOS 清理远端通知，保留本地提醒。设备离线时服务端绑定可能仍有效。已提交给 APNs 或由 FCM 自动展示的后台通知可以绕过客户端回调，也无法撤回。涉及隐私时请使用通用文案，由 App 登录后读取具体内容。发布前用两台真机分别验证前台、后台、进程终止、离线退出和冷启动点击。

[条件写入和重试约定](../push_backend/push_public_api.md#条件写入)
