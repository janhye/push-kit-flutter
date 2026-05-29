import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:push_kit/push_kit.dart';
import 'package:push_kit/push_kit_support.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sp_util/sp_util.dart';

class _FakePushKitPlatform extends PushKitPlatform {
  _FakePushKitPlatform({
    required this.platformInfo,
    required this.tokenProvider,
  });

  final PushPlatformInfo platformInfo;
  final Future<PushTokenResult> Function() tokenProvider;
  final StreamController<PushTokenResult> _tokenRefreshController =
      StreamController<PushTokenResult>.broadcast();

  @override
  Future<PushPlatformInfo> init() async => platformInfo;

  @override
  Future<PushPlatformInfo> getPlatformInfo() async => platformInfo;

  @override
  Future<PushSupportStatus> isSupported() async => platformInfo.supportStatus;

  @override
  Future<PushPermissionStatus> requestPermission() async {
    return platformInfo.permissionStatus;
  }

  @override
  Future<PushTokenResult> getToken() => tokenProvider();

  @override
  Stream<PushTokenResult> get onTokenRefresh => _tokenRefreshController.stream;

  Future<void> dispose() => _tokenRefreshController.close();
}

class _RecordedRequest {
  const _RecordedRequest({required this.url, required this.payload});

  final Uri url;
  final Map<String, dynamic> payload;
}

const PushPlatformInfo _platformInfo = PushPlatformInfo(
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
    PushCapability(provider: 'fcm', available: true, active: true),
  ],
  supportStatus: PushSupportStatus.supported,
  permissionStatus: PushPermissionStatus.authorized,
  activeProvider: 'fcm',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PushKitSupportService', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      await SpUtil.getInstance();
      await _clearPushStorage();
    });

    testWidgets('reactivation after logout upserts cached token on login', (
      WidgetTester tester,
    ) async {
      final List<_RecordedRequest> requests = <_RecordedRequest>[];
      String? currentUserId = 'user-a';
      final PushBackendClient backendClient = PushBackendClient(
        config: PushBackendConfig(
          baseUrl: 'https://push.example.com',
          tenantId: 'tenant-demo',
          appId: 'com.example.app',
          bearerTokenProvider: () => 'ingest-token',
        ),
        client: MockClient((http.Request request) async {
          requests.add(
            _RecordedRequest(
              url: request.url,
              payload: jsonDecode(request.body) as Map<String, dynamic>,
            ),
          );
          return http.Response('{"code":0,"message":"ok"}', 200);
        }),
      );

      final _FakePushKitPlatform initialPlatform = _FakePushKitPlatform(
        platformInfo: _platformInfo,
        tokenProvider: () async => const PushTokenResult(
          token: 'token-1',
          provider: 'fcm',
          supportStatus: PushSupportStatus.supported,
          available: true,
        ),
      );
      PushKitPlatform.instance = initialPlatform;
      final PushKitSupportService initialService = PushKitSupportService(
        config: PushKitSupportConfig(
          backendClient: backendClient,
          currentUserIdProvider: () => currentUserId,
          autoRequestPermission: false,
          autoRefreshTokenOnResume: false,
        ),
      );
      initialService.start();
      await _pumpAsync(tester);
      await initialService.deactivateCurrentInstallation(reason: 'logout');
      initialService.dispose();
      await initialPlatform.dispose();

      requests.clear();
      currentUserId = 'user-b';
      final _FakePushKitPlatform restartedPlatform = _FakePushKitPlatform(
        platformInfo: _platformInfo,
        tokenProvider: () async {
          throw const PushKitException(
            code: 'token_fetch_failed',
            message: 'offline',
          );
        },
      );
      PushKitPlatform.instance = restartedPlatform;
      final PushKitSupportService restartedService = PushKitSupportService(
        config: PushKitSupportConfig(
          backendClient: backendClient,
          currentUserIdProvider: () => currentUserId,
          autoRequestPermission: false,
          autoRefreshTokenOnResume: false,
        ),
      );
      restartedService.start();
      await tester.pump();

      await restartedService.handleLoginStateChanged(reason: 'user_login');
      await _pumpAsync(tester);

      final _RecordedRequest request = requests.last;
      expect(request.url.path, endsWith('/installations/upsert'));
      expect(request.payload['user_id'], 'user-b');
      expect(request.payload['provider'], 'fcm');
      expect(request.payload['push_token'], 'token-1');
      expect(request.payload['token_status'], 'active');
      expect(request.payload['installation_status'], 'active');

      restartedService.dispose();
      await restartedPlatform.dispose();
    });

    testWidgets('resume with cached token forces installation upsert', (
      WidgetTester tester,
    ) async {
      final List<_RecordedRequest> requests = <_RecordedRequest>[];
      final PushBackendClient backendClient = PushBackendClient(
        config: PushBackendConfig(
          baseUrl: 'https://push.example.com',
          tenantId: 'tenant-demo',
          appId: 'com.example.app',
          bearerTokenProvider: () => 'ingest-token',
        ),
        client: MockClient((http.Request request) async {
          requests.add(
            _RecordedRequest(
              url: request.url,
              payload: jsonDecode(request.body) as Map<String, dynamic>,
            ),
          );
          return http.Response('{"code":0,"message":"ok"}', 200);
        }),
      );

      final _FakePushKitPlatform warmPlatform = _FakePushKitPlatform(
        platformInfo: _platformInfo,
        tokenProvider: () async => const PushTokenResult(
          token: 'token-1',
          provider: 'fcm',
          supportStatus: PushSupportStatus.supported,
          available: true,
        ),
      );
      PushKitPlatform.instance = warmPlatform;
      final PushKitSupportService warmService = PushKitSupportService(
        config: PushKitSupportConfig(
          backendClient: backendClient,
          autoRequestPermission: false,
          autoRefreshTokenOnResume: false,
        ),
      );
      warmService.start();
      await _pumpAsync(tester);
      warmService.dispose();
      await warmPlatform.dispose();

      requests.clear();
      final _FakePushKitPlatform resumedPlatform = _FakePushKitPlatform(
        platformInfo: _platformInfo,
        tokenProvider: () async {
          throw const PushKitException(
            code: 'token_fetch_failed',
            message: 'offline',
          );
        },
      );
      PushKitPlatform.instance = resumedPlatform;
      final PushKitSupportService resumedService = PushKitSupportService(
        config: PushKitSupportConfig(
          backendClient: backendClient,
          autoRequestPermission: false,
          autoRefreshTokenOnResume: false,
        ),
      );
      resumedService.start();
      await _pumpAsync(tester);
      requests.clear();

      resumedService.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await _pumpAsync(tester);

      final _RecordedRequest request = requests.last;
      expect(request.url.path, endsWith('/installations/upsert'));
      expect(request.payload['provider'], 'fcm');
      expect(request.payload['push_token'], 'token-1');
      expect(request.payload['token_status'], 'active');
      expect(request.payload['installation_status'], 'active');

      resumedService.dispose();
      await resumedPlatform.dispose();
    });
  });
}

Future<void> _pumpAsync(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 10));
}

Future<void> _clearPushStorage() async {
  const List<String> keys = <String>[
    'push.installation_id',
    'push.installation_status',
    'push.last_synced_token',
    'push.last_synced_user_id',
    'push.last_synced_provider',
    'push.has_synced',
    'push.last_sync_at',
    'push.last_sync_action',
    'push.pending_deactivate_reason',
    'push.pending_deactivate_user_id',
    'push.cached_token',
    'push.cached_token_provider',
    'push.cached_token_support_status',
    'push.cached_token_available',
    'push.cached_token_updated_at',
  ];
  for (final String key in keys) {
    await SpUtil.remove(key);
  }
}
