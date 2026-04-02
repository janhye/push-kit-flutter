import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:push_kit/push_kit.dart';

class _FakePushKitPlatform extends PushKitPlatform {
  final StreamController<PushMessage> _messageController =
      StreamController<PushMessage>.broadcast();

  @override
  Future<PushPlatformInfo> init() async => getPlatformInfo();

  @override
  Future<PushPlatformInfo> getPlatformInfo() async {
    return const PushPlatformInfo(
      platform: PushPlatform.android,
      manufacturer: 'Google',
      brand: 'Pixel',
      model: 'Pixel 9',
      gmsAvailable: true,
      fcmSupported: true,
      fcmInitialized: true,
      fcmTokenAvailable: false,
      networkDegraded: false,
      providerCandidates: <PushCapability>[
        PushCapability(provider: 'fcm', available: true, active: true),
      ],
      supportStatus: PushSupportStatus.supported,
      permissionStatus: PushPermissionStatus.authorized,
      activeProvider: 'fcm',
    );
  }

  @override
  Future<PushSupportStatus> isSupported() async => PushSupportStatus.supported;

  @override
  Future<PushPermissionStatus> requestPermission() async {
    return PushPermissionStatus.authorized;
  }

  @override
  Future<PushTokenResult> getToken() async {
    return const PushTokenResult(
      token: 'abc',
      provider: 'fcm',
      supportStatus: PushSupportStatus.supported,
      available: true,
    );
  }

  @override
  Stream<PushMessage> get onMessage => _messageController.stream;
}

void main() {
  test('facade delegates to platform interface', () async {
    PushKitPlatform.instance = _FakePushKitPlatform();

    expect(await PushKit.instance.isSupported(), PushSupportStatus.supported);
    expect((await PushKit.instance.getToken()).provider, 'fcm');
    expect((await PushKit.instance.getPlatformInfo()).manufacturer, 'Google');
  });
}
