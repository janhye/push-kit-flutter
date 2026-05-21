import 'dart:async';

import 'package:push_kit/push_kit.dart';

import 'push_backend_client.dart';

typedef PushStringValueProvider = String? Function();
typedef PushForegroundMessageHandler =
    FutureOr<void> Function(PushMessage message);

class PushKitAppSupportConfig {
  PushKitAppSupportConfig({
    required this.backendClient,
    this.currentUserIdProvider,
    this.appVersionProvider,
    this.buildNumberProvider,
    this.localeProvider,
    this.timezoneProvider,
    this.onForegroundMessage,
    this.installationIdPrefix = 'push-installation',
    this.autoRequestPermission = true,
    this.autoRefreshTokenOnResume = true,
    this.maxEventLogEntries = 40,
  });

  final PushBackendClient backendClient;
  final PushStringValueProvider? currentUserIdProvider;
  final PushStringValueProvider? appVersionProvider;
  final PushStringValueProvider? buildNumberProvider;
  final PushStringValueProvider? localeProvider;
  final PushStringValueProvider? timezoneProvider;
  final PushForegroundMessageHandler? onForegroundMessage;
  final String installationIdPrefix;
  final bool autoRequestPermission;
  final bool autoRefreshTokenOnResume;
  final int maxEventLogEntries;
}
