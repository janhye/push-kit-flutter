# push_kit

`push_kit` 是面向业务 app 的统一推送入口，封装了：

- 底层 federated plugin 能力
- 可选的 app support 接入层

业务侧通常只需要依赖这一个 package：

```yaml
dependencies:
  push_kit: ^0.3.0
```

## 两个入口

- `package:push_kit/push_kit.dart`
  负责底层推送能力：`init()`、`requestPermission()`、`getToken()`、消息流、点击流、平台状态查询。
- `package:push_kit/push_kit_support.dart`
  负责通用接入流程：权限申请时机、installation/token 同步、登录登出状态刷新、通知事件回传。

## 最小示例

```dart
import 'package:push_kit/push_kit.dart';

final PushKit pushKit = PushKit.instance;

await pushKit.init();
final PushPermissionStatus permission = await pushKit.requestPermission();
final PushTokenResult token = await pushKit.getToken();

pushKit.onMessage.listen((PushMessage message) {
  // Handle message.
});
```

如果你的 app 还需要后端同步、installation 生命周期管理和通用 support 流程，继续引入：

```dart
import 'package:push_kit/push_kit_support.dart';
```

如果你还需要一个现成的 support 调试页，可以额外引入：

```dart
import 'package:push_kit/push_kit_support_debug.dart';
```

## 完整接入文档

完整接入方式、分层建议、后端接口约定、运行时配置示例见：

- [docs/push_kit/push_kit_usage.md](docs/push_kit/push_kit_usage.md)
