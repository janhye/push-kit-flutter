import 'dart:async';
import 'package:push_kit/push_kit.dart';

class TestIosPlatform extends PushKitPlatform {
  String? environment = 'production';
  String? token = 'initial';
  String? tokenEnvironment = 'production';
  bool offline = false;
  int initCount = 0;
  @override
  Future<PushPlatformInfo> init() async {
    initCount++;
    return getPlatformInfo();
  }

  Completer<PushTokenResult>? pending;
  final pendingStarted = Completer<void>();
  final refresh = StreamController<PushTokenResult>.broadcast();
  final messages = StreamController<PushMessage>.broadcast();
  final taps = StreamController<PushTapEvent>.broadcast();

  @override
  Stream<PushMessage> get onMessage => messages.stream;

  @override
  Stream<PushTapEvent> get onNotificationTap => taps.stream;

  @override
  Future<PushPlatformInfo> getPlatformInfo() async => PushPlatformInfo.fromMap({
    'platform': 'ios',
    'activeProvider': 'apns',
    'apnsEnvironment': environment,
    'appVersion': '1.2.3',
    'buildNumber': '51',
    'permissionStatus': 'authorized',
    'supportStatus': 'supported',
  });

  @override
  Future<PushTokenResult> getToken() async {
    if (pending != null) {
      pendingStarted.complete();
      return pending!.future;
    }
    if (offline) {
      throw const PushKitException(code: 'offline', message: 'offline');
    }
    return result(token, tokenEnvironment);
  }

  PushTokenResult result(String? value, String? env) =>
      PushTokenResult.fromMap({
        'provider': 'apns',
        'lastUpdatedAt': DateTime.now().millisecondsSinceEpoch,
        'token': value,
        'available': value != null,
        'apnsEnvironment': env,
        'supportStatus': 'supported',
      });

  @override
  Stream<PushTokenResult> get onTokenRefresh => refresh.stream;
}
