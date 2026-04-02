import 'package:push_kit_platform_interface/push_kit_platform_interface.dart';

export 'package:push_kit_platform_interface/push_kit_platform_interface.dart';

class PushKit {
  PushKit._();

  static final PushKit instance = PushKit._();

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
