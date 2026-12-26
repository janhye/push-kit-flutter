# Push Service 接入清单

Flutter 0.10.0 及后续版本的 [PushSession 托管模式](../push_kit/managed_sessions.md)使用[条件写入](push_public_api.md#条件写入)。下文的三个安装接口路径供旧客户端使用。请分别验证存量安装升级、同账号重登、离线退出和切号后的旧消息拦截。

本文档面向 App 和业务后端接入方，目标是让接入同学拿到这 1 页后就知道还缺什么、先做什么、联调怎么验。

配套主文档：

- 对外 API 契约：[push_public_api.md](./push_public_api.md)
- App 与后端调用流程：[push_app_backend_flow.md](./push_app_backend_flow.md)

## 1. 接入前必须确认的信息

在开始联调前，Push Service 提供方应明确给出以下参数：

- `base_url`
- `tenant_id`
- `app_id`
- 按角色拆分的 Bearer Token 或 API key（例如 `push:ingest`、`push:send`、`push:read`、`push:provider_receipt`）
- 联调环境说明，例如 `dev` / `staging` / `prod`

建议同时明确以下约定，避免联调时反复对口：

- `installation_id` 的生成与持久化规则
- `message.data` 中业务自定义字段的约定
- App 如何从通知 payload 中拿到 `message_id` 与 `provider`

默认业务路径：

- `scoped_base_path = /v1/tenants/:tenant_id/apps/:app_id`

## 2. App 侧接入清单

App 至少需要接入以下 4 类调用：

1. installation 注册或 token 更新：
   `POST <scoped_base_path>/installations/upsert`
2. installation 状态心跳：
   `POST <scoped_base_path>/installations/status`
3. 退出登录或停用：
   `POST <scoped_base_path>/installations/deactivate`
4. 客户端事件回传：
   `POST <scoped_base_path>/events/delivered`
   `POST <scoped_base_path>/events/open`

App 侧需要落实的关键点：

- 首次启动、重新安装、token 刷新、登录用户变化时调用 `upsert`
- 仅状态变化且 token 未变化时调用 `status`
- 首次安装可先上报无 token 状态。旧 APNs 环境不明或签名环境切换时，等到当前环境的 token 到达再更新绑定
- 仅 APNs token 注册带顶层 `apns_environment`，开发签名用 `sandbox`，生产签名用 `production`
- 核对版本号、构建号及清空业务偏好后的安装 ID
- 传 `push_token` 时必须同时传 `provider`
- scoped 路径请求体不要再传 `app_id`
- 退出登录时必须调用 `deactivate`，且 `reason` 使用 `logout`
- 收到通知后尽快上报 `delivered`
- 用户点击通知后上报 `open`

App 联调前自查：

- 是否稳定持久化 `installation_id`
- 旧版升级时，登录、退出和清理业务偏好后，安装 ID 是否保持一致
- 退出后，回到前台、刷新 token 或刷新配置是否仍保持停用
- 再次登录时，是否调用了 `handleLoginStateChanged()`，并在匹配当前签名的 APNs token 到达后恢复注册
- 切换租户、App 或用户后，旧通知点击及退出重试是否仍与原目标隔离
- 两个进程并发注册和退出，迟到的注册响应是否不能覆盖已保存的退出状态
- 服务端返回 `installation_deactivated=false` 时，是否保留未确认的退出，并区分 `token_invalid` 后新 token 的正常注册
- 计划使用 0.8.0 回滚时，是否核对单一生产目标、安装 ID、退出状态和未完成的操作，并验证未登录时不会调用旧版配置激活逻辑
- 是否能区分 token 变化和纯状态变化
- 是否能正确传 `permission_status`、`support_status`、`installation_status`
- 是否能从通知 payload 中提取 `message_id`
- 是否知道当前 `provider`

## 3. 业务后端接入清单

业务后端至少需要接入以下 3 个接口：

1. 创建消息：
   `POST <scoped_base_path>/messages`
2. 查询消息聚合状态：
   `GET <scoped_base_path>/messages/:message_id`
3. 查询单条投递状态：
   `GET <scoped_base_path>/deliveries/:delivery_id`

业务后端需要落实的关键点：

- 所有发送与查询请求都带 `Authorization: Bearer <token>`
- 请求路径必须命中正确的 `tenant_id + app_id`
- scoped 路径下请求体不要再传 `app_id`
- 发送目标目前仅支持 `user` 和 `installation`，且二者只能二选一
- 发消息后保存 `message_id`，用于查询和排障
- 不要把 `accepted=true` 误解为“用户已收到”

业务后端联调前自查：

- 是否已拿到可用 Bearer Token / API key 及对应 scope
- 这些凭证是否已经按用途拆分，而不是把 `push:ingest`、`push:send`、`push:read`、`push:provider_receipt` 混成一把通用 key
- 是否清楚本业务使用哪个 `tenant_id + app_id`
- 是否明确用 `user` 发送还是用 `installation` 发送
- 是否有地方持久化 `message_id`
- 是否有查询链路用于排障

## 4. 推荐联调顺序

建议按下面顺序联调：

1. App 调 `installations/upsert`，确认 installation 已登记
2. 业务后端调 `messages`，确认返回 `message_id`
3. 业务后端查 `messages/:message_id`，确认消息进入预期状态
4. App 收到通知后回传 `events/delivered`
5. App 点击通知后回传 `events/open`
6. 业务后端再次查询消息状态，确认聚合状态推进
7. App 执行退出登录，调用 `installations/deactivate`
8. 业务后端再次发送，确认该 installation 不再命中
9. 重新登录并上报当前 token，确认恢复绑定，且同一次安装仍使用原 ID
10. 使用隔离测试账号指定 `options.apns_environment=sandbox`，确认只命中 Sandbox 设备

## 5. 最容易漏掉的几件事

- `push_token = null` 是合法状态，不代表 installation 无效
- `accepted=true` 只表示 Push Service 已接收请求，不表示已送达用户
- `deactivate` 不是可选优化，而是退出登录时的必要动作
- `message_id` 必须保存，否则后续很难查状态
- `provider/receipts` 通常不是 App 直接对接的接口，而是 provider 回调接入层或内部适配器使用

## 6. 什么时候还需要看别的文档

以下场景只看这 1 页还不够：

- 要看字段和错误码细节：
  查看 [push_public_api.md](./push_public_api.md)
- 要看调用时机和状态流转：
  查看 [push_app_backend_flow.md](./push_app_backend_flow.md)
- 需要配置 provider 或排查服务端问题时，联系 Push Service 提供方。
