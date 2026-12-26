# Push Service App 与后端调用流程说明

Flutter 0.10.0 及后续版本的 [PushSession 托管模式](../push_kit/managed_sessions.md)使用[条件写入](push_public_api.md#条件写入)。下文的三个安装接口路径供旧客户端使用。请分别验证存量安装升级、同账号重登、离线退出和切号后的旧消息拦截。

本文档基于 [push_public_api.md](./push_public_api.md) 整理 App、业务后端、Push Service 与 Provider 之间的主要调用链路，帮助客户端、服务端接入方快速对齐接口使用时机与状态流转。

文中默认使用：

- `scoped_base_path = /v1/tenants/:tenant_id/apps/:app_id`

## 1. 参与角色

- App：移动端应用，负责 installation 注册、状态同步、客户端事件上报
- 业务后端：业务系统服务端，负责创建消息、查询消息和投递结果
- Push Service API：统一推送服务 HTTP 接口
- Provider：APNs、FCM 等推送通道

## 2. 总体原则

- `tenant_id + app_id` 是所有数据与发送配置的隔离边界
- `installation_id` 是设备安装实例主键
- App 侧 installation 生命周期接口与客户端事件上报都需要携带 tenant-scoped ingest Bearer Token
- 业务后端的消息创建与查询接口需要 `Authorization: Bearer <token>`，并命中对应 `tenant_id + app_id`
- 向 Push Service 提供方获取对应的 Bearer Token，并按调用方需要的 scope 分配凭证
- scoped 路径请求体不再接受 `app_id`
- `push_token = null` 是合法状态，表示当前 installation 暂时不可接收推送，但 installation 仍然有效

## 3. App 侧调用流程

### 3.1 首次启动、重新安装、token 刷新

适用场景：

- App 首次启动并完成推送初始化
- `push_token` 发生变化
- `user_id` 绑定关系发生变化
- `active_provider` 发生变化

调用接口：

- `POST <scoped_base_path>/installations/upsert`

关键点：

- 首次安装可先上报无 token 状态。旧 APNs 环境不明或签名环境切换时，等到当前环境的 token 到达再更新绑定
- 仅 APNs token 注册带顶层 `apns_environment`，开发签名用 `sandbox`，生产签名用 `production`
- 核对版本号、构建号及清空业务偏好后的安装 ID
- `platform`、`permission_status`、`support_status`、`installation_status`、`last_seen_at` 是关键必填字段
- 如果用户已经登录，可以同时上报 `user_id`
- 如果 token 已刷新，应同时带上最新的 `push_token`、`provider`、`token_status`、`token_updated_at`

```mermaid
sequenceDiagram
    participant App as App
    participant API as Push Service API

    App->>API: POST <scoped_base_path>/installations/upsert
    Note over App,API: scoped 路径已提供 tenant_id 与 app_id；请求体上报 installation_id、platform、user_id、active_provider、push_token、permission_status、support_status、last_seen_at
    API-->>App: code=0, data.registered=true/false
    API-->>App: data.user_bound=true/false
    API-->>App: data.token_accepted=true/false
```

### 3.2 App 存活期间的状态心跳

适用场景：

- App 冷启动或回到前台
- 通知权限变化
- 设备推送能力变化
- 网络退化导致 provider 可用性变化
- 仅状态变化，token 没变化

调用接口：

- `POST <scoped_base_path>/installations/status`

关键点：

- 该接口只同步 installation 状态，不更新 token
- 如果 token 也变了，应改用 `upsert`
- 推荐在前后台切换、权限状态变化、provider 初始化状态变化时调用

```mermaid
sequenceDiagram
    participant App as App
    participant API as Push Service API

    App->>API: POST <scoped_base_path>/installations/status
    Note over App,API: scoped 路径已提供 tenant_id 与 app_id；请求体上报 installation_id、user_id、active_provider、permission_status、support_status、installation_status、last_seen_at
    API-->>App: code=0, data.synced=true
```

### 3.3 登录、切换账号、退出登录

建议处理方式：

- 登录后：调用 `upsert` 或 `status`，把最新 `user_id` 同步到服务端
- 切换账号：优先调用 `upsert`，确保 installation 与新用户绑定关系落库
- 退出登录：调用 `POST <scoped_base_path>/installations/deactivate`

停用接口：

- `POST <scoped_base_path>/installations/deactivate`

关键点：

- App 主动退出登录时，`reason` 应使用 `logout`
- `reason=logout` 时检查 `installation_deactivated`。如果返回 `false`，保留退出操作和原时间戳，避免重试时覆盖新用户的绑定。
- 使用 support 层时，登录后显式调用 `handleLoginStateChanged()`。配置就绪回调不能单独恢复已退出的安装。
- `reason=token_invalid` 主要用于 token 失效处理；它只更新 token 状态，不等价于用户退出登录

```mermaid
sequenceDiagram
    participant App as App
    participant API as Push Service API

    App->>API: POST <scoped_base_path>/installations/deactivate
    Note over App,API: scoped 路径已提供 tenant_id 与 app_id；请求体上报 installation_id、user_id、reason、deactivated_at
    API-->>App: code=0, data.processed=true
    API-->>App: data.installation_deactivated=true
    API-->>App: data.binding_cleared=true
```

### 3.4 客户端收到通知后的事件回传

送达上报：

- `POST <scoped_base_path>/events/delivered`

打开上报：

- `POST <scoped_base_path>/events/open`

关键点：

- `message_id`、`installation_id`、`provider` 加上路径中的 `tenant_id + app_id` 是核心关联键
- `raw_payload` 建议透传原始通知内容，便于排障
- 服务端如果能定位到 delivery，会推进 delivery 与 message 聚合状态

```mermaid
sequenceDiagram
    participant App as App
    participant API as Push Service API

    App->>API: POST <scoped_base_path>/events/delivered
    API-->>App: code=0, data.accepted=true
    App->>API: POST <scoped_base_path>/events/open
    API-->>App: code=0, data.accepted=true
```

## 4. 业务后端调用流程

### 4.1 创建消息并进入异步派发

调用接口：

- `POST <scoped_base_path>/messages`

关键点：

- 需要 Bearer Token
- 该 Token 至少要具备 `push:send`
- `target.type` 仅支持 `user` 或 `installation`
- `target.type=user` 时只传 `user_id`；`target.type=installation` 时只传 `installation_id`
- 服务端成功接收后，会创建 `message`
- 如果命中可投递 installation，会继续生成 `delivery`
- 即使没有命中 installation，消息也可能仍以 `accepted` 成功返回，只是 `delivery_count = 0`

```mermaid
sequenceDiagram
    participant Biz as 业务后端
    participant API as Push Service API
    participant Provider as Push Provider

    Biz->>API: POST <scoped_base_path>/messages
    Note over Biz,API: Authorization: Bearer <token>
    Note over Biz,API: 路径携带 tenant_id + app_id；请求体上报 target + message + options
    API-->>Biz: code=0, data.message_id, accepted=true
    API->>Provider: 按 app_id 下的 provider 配置异步发送
    Provider-->>API: provider 同步响应或后续回执
```

### 4.2 Provider 回执回流

调用接口：

- `POST <scoped_base_path>/provider/receipts`

关键点：

- 该接口通常由 provider 回调接入层、网关或内部适配器调用，不由 App 直接调用
- 推荐为这类调用单独生成只具备 `push:provider_receipt` 的 tenant API key
- 可以通过 `delivery_id` 或 `provider_message_id` 关联到既有 delivery
- 服务端会记录 receipt，并根据结果推进 delivery 状态
- 如果回执表明 token 失效，服务端也会同步处理 token 状态

```mermaid
sequenceDiagram
    participant Provider as Push Provider
    participant API as Push Service API

    Provider->>API: POST <scoped_base_path>/provider/receipts
    Note over Provider,API: 路径携带 tenant_id + app_id；请求体上报 provider、delivery_id/provider_message_id、receipt_status、token_status
    API-->>Provider: code=0, data.accepted=true
```

### 4.3 查询消息与投递状态

查询消息聚合状态：

- `GET <scoped_base_path>/messages/:message_id`

查询单条投递状态：

- `GET <scoped_base_path>/deliveries/:delivery_id`

使用建议：

- 业务后端先用 `message_id` 查询整体状态
- 如果要排查某台设备的具体发送结果，再用 `delivery_id` 查明细
- `message.status` 反映聚合进度，`delivery.delivery_status` 反映单 installation 结果

```mermaid
sequenceDiagram
    participant Biz as 业务后端
    participant API as Push Service API

    Biz->>API: GET <scoped_base_path>/messages/:message_id
    API-->>Biz: 返回 message 聚合状态与 delivery_count
    Biz->>API: GET <scoped_base_path>/deliveries/:delivery_id
    API-->>Biz: 返回 installation_id、provider、delivery_status、attempt_count
```

## 5. 端到端主链路时序

下面是从 App 注册，到业务后端发消息，再到客户端和 provider 共同回传状态的完整主链路：

```mermaid
sequenceDiagram
    participant App as App
    participant Biz as 业务后端
    participant API as Push Service API
    participant Provider as Push Provider

    App->>API: POST <scoped_base_path>/installations/upsert
    API-->>App: installation 已登记

    Biz->>API: POST <scoped_base_path>/messages
    API-->>Biz: 返回 message_id
    API->>Provider: 异步发送 push
    Provider-->>API: provider 接收结果或后续回执

    Provider->>API: POST <scoped_base_path>/provider/receipts
    API-->>Provider: accepted=true

    App->>API: POST <scoped_base_path>/events/delivered
    API-->>App: accepted=true
    App->>API: POST <scoped_base_path>/events/open
    API-->>App: accepted=true

    Biz->>API: GET <scoped_base_path>/messages/:message_id
    API-->>Biz: 返回最终聚合状态
```

## 6. 推荐的状态理解方式

消息常见状态推进：

- `accepted`：API 已接收消息
- `queued`：已经生成待派发任务
- `submitted`：已进入发送流程
- `providerAccepted`：provider 已接受或 receipt 已确认接收
- `deliveredClientReported`：客户端已上报送达
- `opened`：客户端已上报打开

异常状态：

- `providerRejected`：provider 明确拒绝
- `failed`：发送失败或配置错误
- `expired`：超过有效期未完成投递

delivery 常见状态推进：

- `pending -> queued -> sending -> submitted -> providerAccepted`
- 若客户端回传送达/打开，则继续推进到 `deliveredClientReported` 或 `opened`

## 7. App 与业务后端的接入建议

App 侧建议：

- 只要 installation 还存在，就持续维护 installation 状态，而不是仅在拿到 token 后才上报
- token 变化用 `upsert`，纯状态变化用 `status`
- 退出登录时务必调用 `deactivate`，避免用户退出后继续收到推送
- 收到通知后尽快上报 `delivered`，用户点击后上报 `open`

业务后端建议：

- 发消息后保存 `message_id`，用于后续查询与排障
- 不要把 `accepted=true` 误解为用户一定已经收到消息，它只代表 Push Service 已接收创建请求
- 需要精确排障时，应同时结合 `message` 聚合状态、`delivery` 明细状态和客户端事件判断

## 8. 接口选型速查

| 场景 | 接口 |
| --- | --- |
| 首次注册 installation | `POST <scoped_base_path>/installations/upsert` |
| token 刷新 | `POST <scoped_base_path>/installations/upsert` |
| 仅同步前后台或权限状态 | `POST <scoped_base_path>/installations/status` |
| 退出登录或停用 installation | `POST <scoped_base_path>/installations/deactivate` |
| 业务后端发消息 | `POST <scoped_base_path>/messages` |
| 查询消息总体状态 | `GET <scoped_base_path>/messages/:message_id` |
| 查询单台设备投递明细 | `GET <scoped_base_path>/deliveries/:delivery_id` |
| 客户端上报送达 | `POST <scoped_base_path>/events/delivered` |
| 客户端上报打开 | `POST <scoped_base_path>/events/open` |
| provider 回执入站 | `POST <scoped_base_path>/provider/receipts` |
