import 'dart:async';

import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import 'push_kit_exception.dart';
import 'push_types.dart';

abstract class PushKitPlatform extends PlatformInterface {
  PushKitPlatform() : super(token: _token);

  static final Object _token = Object();
  static PushKitPlatform _instance = DefaultPushKitPlatform();

  static PushKitPlatform get instance => _instance;

  static set instance(PushKitPlatform instance) {
    PlatformInterface.verifyToken(instance, _token);
    _instance = instance;
  }

  static void verify(PushKitPlatform instance) {
    PlatformInterface.verifyToken(instance, _token);
  }

  Future<PushPlatformInfo> init() async => getPlatformInfo();

  Future<PushSupportStatus> isSupported() async {
    return (await getPlatformInfo()).supportStatus;
  }

  Future<PushPermissionStatus> requestPermission() async {
    return PushPermissionStatus.unsupported;
  }

  Future<PushTokenResult> getToken() async {
    return const PushTokenResult(
      supportStatus: PushSupportStatus.unsupportedPlatform,
      available: false,
      errorCode: 'unsupported_platform',
      errorMessage: 'Push is not implemented for this platform.',
    );
  }

  Future<PushPlatformInfo> getPlatformInfo() async {
    return const PushPlatformInfo(
      platform: PushPlatform.unknown,
      manufacturer: 'unknown',
      brand: 'unknown',
      model: 'unknown',
      gmsAvailable: false,
      fcmSupported: false,
      fcmInitialized: false,
      fcmTokenAvailable: false,
      networkDegraded: false,
      providerCandidates: <PushCapability>[],
      supportStatus: PushSupportStatus.unsupportedPlatform,
      permissionStatus: PushPermissionStatus.unsupported,
    );
  }

  Stream<PushMessage> get onMessage => const Stream<PushMessage>.empty();

  Stream<PushTapEvent> get onNotificationTap =>
      const Stream<PushTapEvent>.empty();

  Stream<PushTokenResult> get onTokenRefresh =>
      const Stream<PushTokenResult>.empty();

  Stream<PushKitException> get onError =>
      const Stream<PushKitException>.empty();
}

final class DefaultPushKitPlatform extends PushKitPlatform {}
