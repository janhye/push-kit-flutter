import 'package:push_kit_platform_interface/push_kit_platform_interface.dart';

void main() {
  const PushPlatformInfo info = PushPlatformInfo(
    platform: PushPlatform.android,
    manufacturer: 'Google',
    brand: 'Pixel',
    model: 'Pixel',
    gmsAvailable: true,
    fcmSupported: true,
    fcmInitialized: false,
    fcmTokenAvailable: false,
    networkDegraded: false,
    providerCandidates: <PushCapability>[
      PushCapability(provider: 'fcm', available: true, active: true),
    ],
    supportStatus: PushSupportStatus.notInitialized,
    permissionStatus: PushPermissionStatus.notDetermined,
    activeProvider: 'fcm',
  );
  print(info.toMap());
}
