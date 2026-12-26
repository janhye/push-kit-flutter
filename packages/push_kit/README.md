# push_kit

`push_kit` 是 [Push Kit for Flutter](../../README.md) 的应用入口，统一封装 Android FCM 和 iOS APNs。宿主应用只需依赖这个包，Flutter 会自动选择对应的平台实现。

从 Git 接入前，请按[仓库安装说明](../../README.md#安装)添加依赖，并完成[宿主应用的平台配置](../../README.md#平台支持)。[快速开始](../../README.md#快速开始)提供初始化和获取 token 的示例。

| Dart 入口 | 用途 |
| --- | --- |
| `package:push_kit/push_kit.dart` | `PushKit.bind`、初始化、权限、设备 token、平台状态、消息与点击事件 |
| `package:push_kit/push_kit_support.dart` | 可选的 installation 与 token 同步、登录和登出状态刷新、通知事件回传 |
| `package:push_kit/push_kit_support_debug.dart` | 可选的 `PushKitDebugPage`，用于查看权限、token 和同步状态 |

需要登录、切号和退出的应用，先完成服务端升级，再按[托管会话指南](docs/push_kit/managed_sessions.md)在启动时调用一次 `PushKit.bind(session: auth.sessionChanges, resolve: api.resolvePushContext)`。登录流程只维护业务会话。旧版 `PushKitSupportService` 接口继续可用。

参见[接入指南](docs/push_kit/push_kit_usage.md)、[服务端 App API](docs/push_backend/push_public_api.md)和[示例应用](example/README.md)。

本包采用 [Apache License 2.0](LICENSE)。
