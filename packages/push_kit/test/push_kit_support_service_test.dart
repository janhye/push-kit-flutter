import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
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
  appVersion: '3.1',
  buildNumber: '206',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PushKitSupportService', () {
    late Directory directory;
    const channel = MethodChannel(PushKitChannels.method);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    tearDown(() async {
      messenger.setMockMethodCallHandler(channel, null);
      await directory.delete(recursive: true);
    });
    setUp(() async {
      directory = await Directory.systemTemp.createTemp('push-android-test');
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'getPushStorageDirectory');
        return directory.path;
      });
      SharedPreferences.setMockInitialValues(<String, Object>{});
      await SpUtil.getInstance();
      // SpUtil also caches the preferences singleton across tests.
      await SpUtil.clear();
    });

    test(
      'legacy Android ID and usable FCM snapshot survive an offline upgrade',
      () async {
        await SpUtil.putString('push.installation_id', 'previous-installation');
        await SpUtil.putString('push.cached_token', 'previous-fcm');
        await SpUtil.putString('push.cached_token_provider', 'fcm');
        await SpUtil.putString('push.cached_token_support_status', 'supported');
        await SpUtil.putString('push.cached_token_available', 'true');
        final platform = _FakePushKitPlatform(
          platformInfo: _platformInfo,
          tokenProvider: () async =>
              throw const PushKitException(code: 'offline', message: 'offline'),
        );
        PushKitPlatform.instance = platform;
        final calls = <Map<String, dynamic>>[];
        final api = PushBackendClient(
          config: PushBackendConfig(
            baseUrl: 'https://example.invalid',
            tenantId: 'fixture',
            appId: 'app',
            bearerTokenProvider: () => 'fixture',
          ),
          client: MockClient((request) async {
            calls.add(jsonDecode(request.body) as Map<String, dynamic>);
            return http.Response('{"code":0,"message":"ok"}', 200);
          }),
        );
        final config = PushKitSupportConfig(
          backendClient: api,
          autoRequestPermission: false,
        );
        final initial = PushKitSupportService(config: config)..start();
        await initial.ready;
        initial.dispose();
        await SpUtil.clear();
        final restarted = PushKitSupportService(config: config)..start();
        await restarted.ready;
        restarted.dispose();
        await platform.dispose();
        expect(calls, hasLength(2));
        for (final body in calls) {
          expect(body['installation_id'], 'previous-installation');
          expect(body['push_token'], 'previous-fcm');
          expect(body['provider'], 'fcm');
          expect(body, isNot(contains('apns_environment')));
        }
      },
    );

    test('reactivation after logout upserts cached token on login', () async {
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
      await initialService.ready;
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
      await restartedService.ready;

      await restartedService.handleLoginStateChanged(reason: 'user_login');

      final _RecordedRequest request = requests.last;
      expect(request.url.path, endsWith('/installations/upsert'));
      expect(request.payload['user_id'], 'user-b');
      expect(request.payload['provider'], 'fcm');
      expect(request.payload, isNot(contains('apns_environment')));
      expect(request.payload['app_version'], '3.1');
      expect(request.payload['build_number'], '206');
      expect(request.payload['push_token'], 'token-1');
      expect(request.payload['token_status'], 'active');
      expect(request.payload['installation_status'], 'active');

      restartedService.dispose();
      await restartedPlatform.dispose();
    });

    test('resume with cached token forces installation upsert', () async {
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
      await warmService.ready;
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
      await resumedService.ready;
      requests.clear();

      final resumed = Completer<void>();
      resumedService.addListener(() {
        if (resumedService.lastSyncAction == 'upsert:app_resumed' &&
            !resumedService.isSyncing &&
            !resumed.isCompleted) {
          resumed.complete();
        }
      });
      resumedService.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await resumed.future.timeout(const Duration(seconds: 5));

      final _RecordedRequest request = requests.last;
      expect(request.url.path, endsWith('/installations/upsert'));
      expect(request.payload['provider'], 'fcm');
      expect(request.payload, isNot(contains('apns_environment')));
      expect(request.payload['app_version'], '3.1');
      expect(request.payload['build_number'], '206');
      expect(request.payload['push_token'], 'token-1');
      expect(request.payload['token_status'], 'active');
      expect(request.payload['installation_status'], 'active');

      resumedService.dispose();
      await resumedPlatform.dispose();
    });
  });
}
