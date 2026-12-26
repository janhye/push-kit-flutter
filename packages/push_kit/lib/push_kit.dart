import 'package:push_kit_platform_interface/push_kit_platform_interface.dart';

import 'support/push_binding.dart';

export 'package:push_kit_platform_interface/push_kit_platform_interface.dart';
export 'support/push_backend_client.dart'
    show PushBackendClient, PushBackendConfig;
export 'support/push_binding.dart'
    show PushBinding, PushContext, PushResolver, PushLegacyInstallation;
export 'push_kit_migration.dart' show loadPushAccountV1;
export 'support/push_message_formatter.dart';
export 'support/push_kit_support_config.dart'
    show PushSession, PushLegacyBinding, PushLegacyBindings, PushMigration;

class PushKit {
  PushKit._();

  static final PushKit instance = PushKit._();

  /// Bind once at startup. Only the business session drives account changes.
  static const bind = PushBinding.new;

  Future<PushPlatformInfo> init() => PushKitPlatform.instance.init();

  Future<PushSupportStatus> isSupported() =>
      PushKitPlatform.instance.isSupported();

  Future<PushPermissionStatus> requestPermission() {
    return PushKitPlatform.instance.requestPermission();
  }

  Future<PushTokenResult> getToken() => PushKitPlatform.instance.getToken();

  Future<PushPlatformInfo> getPlatformInfo() {
    return PushKitPlatform.instance.getPlatformInfo();
  }

  Stream<PushMessage> get onMessage => PushKitPlatform.instance.onMessage;

  Stream<PushTapEvent> get onNotificationTap {
    return PushKitPlatform.instance.onNotificationTap;
  }

  Stream<PushTokenResult> get onTokenRefresh {
    return PushKitPlatform.instance.onTokenRefresh;
  }

  Stream<PushKitException> get onError => PushKitPlatform.instance.onError;
}

final PushKit pushKit = PushKit.instance;
