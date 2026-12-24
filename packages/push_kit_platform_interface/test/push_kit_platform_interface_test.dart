import 'package:push_kit_platform_interface/push_kit_platform_interface.dart';
import 'package:test/test.dart';

void main() {
  group('push models', () {
    test('platform info serializes provider candidates', () {
      const PushPlatformInfo info = PushPlatformInfo(
        platform: PushPlatform.android,
        manufacturer: 'Google',
        brand: 'Pixel',
        model: 'Pixel 9',
        gmsAvailable: true,
        fcmSupported: true,
        fcmInitialized: true,
        fcmTokenAvailable: true,
        networkDegraded: false,
        providerCandidates: <PushCapability>[
          PushCapability(
            provider: 'fcm',
            available: true,
            active: true,
            reason: 'gms_available',
            requiresGms: true,
            requiresNetwork: true,
          ),
        ],
        supportStatus: PushSupportStatus.supported,
        permissionStatus: PushPermissionStatus.authorized,
        activeProvider: 'fcm',
      );

      final PushPlatformInfo rebuilt = PushPlatformInfo.fromMap(info.toMap());
      expect(rebuilt.platform, PushPlatform.android);
      expect(rebuilt.providerCandidates.single.provider, 'fcm');
      expect(rebuilt.supportStatus, PushSupportStatus.supported);
    });

    test('token result and exception keep structured data', () {
      final PushTokenResult token = PushTokenResult.fromMap(<Object?, Object?>{
        'token': 'abc',
        'provider': 'apns',
        'supportStatus': 'supported',
        'available': true,
      });
      final PushKitException exception =
          PushKitException.fromMap(<Object?, Object?>{
            'code': 'token_timeout',
            'message': 'Timed out.',
            'supportStatus': 'degradedNetworkUnavailable',
          });

      expect(token.provider, 'apns');
      expect(token.available, isTrue);
      expect(
        exception.supportStatus,
        PushSupportStatus.degradedNetworkUnavailable,
      );
    });

    test('iOS channel keeps the APNs environment and build metadata', () {
      final info = PushPlatformInfo.fromMap({
        'platform': 'ios',
        'apnsEnvironment': 'sandbox',
        'appVersion': '2.1.3',
        'buildNumber': '102',
      });
      expect(info.toMap(), containsPair('apnsEnvironment', 'sandbox'));
      expect(info.toMap(), containsPair('appVersion', '2.1.3'));
      expect(info.toMap(), containsPair('buildNumber', '102'));
      for (final environment in ['production', 'sandbox']) {
        final result = PushTokenResult.fromMap({
          'provider': 'apns',
          'apnsEnvironment': environment,
          'token': 'fixture',
          'available': true,
        });
        expect(result.toMap(), containsPair('apnsEnvironment', environment));
      }
      for (final invalid in [null, 'debug', '', 'Production']) {
        expect(
          PushTokenResult.fromMap({'apnsEnvironment': invalid}).toMap(),
          isNot(contains('apnsEnvironment')),
        );
      }
    });

    test('default platform stays unsupported', () async {
      final PushPlatformInfo info = await DefaultPushKitPlatform()
          .getPlatformInfo();
      expect(info.supportStatus, PushSupportStatus.unsupportedPlatform);
      expect(info.permissionStatus, PushPermissionStatus.unsupported);
    });
  });
}
