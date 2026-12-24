import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:push_kit/push_kit.dart';
import 'package:push_kit/push_kit_support.dart';
import 'package:push_kit/support/push_installation_store.dart';
import 'package:push_kit/support/push_registration_identity.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sp_util/sp_util.dart';

import 'fixtures/ios_platform.dart';

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const channel = MethodChannel(PushKitChannels.method);
  late TestIosPlatform ios;
  late Directory directory;
  late List<Map<String, dynamic>> requests;
  late List<PushKitSupportService> services;
  late PushBackendClient backend;
  bool rejectLogout = false;
  late bool noEffect;
  Completer<void>? upsertStarted, upsertResponse;
  late bool missingInstallation, tokenAccepted;
  File? corruptAfterRequest;
  Completer<void>? logoutResponse, logoutStarted;
  late String app, tenant, base, key;
  String? user;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('push-store-test');
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'getPushStorageDirectory');
      return directory.path;
    });
    SharedPreferences.setMockInitialValues({});
    rejectLogout = false;
    noEffect = false;
    upsertStarted = null;
    upsertResponse = null;
    missingInstallation = false;
    tokenAccepted = true;
    corruptAfterRequest = null;
    logoutResponse = null;
    logoutStarted = null;
    app = 'app';
    tenant = 'fixture';
    user = 'user';
    base = 'https://example.org';
    key = 'fixture-key';
    ios = TestIosPlatform();
    PushKitPlatform.instance = ios;
    services = [];
    requests = [];
    backend = PushBackendClient(
      config: PushBackendConfig.runtime(
        baseUrlProvider: () => base,
        tenantIdProvider: () => tenant,
        appIdProvider: () => app,
        bearerTokenProvider: () => key,
      ),
      client: MockClient((http.Request request) async {
        requests.add({
          'path': request.url.path,
          'host': request.url.host,
          'auth': request.headers['Authorization'],
          ...jsonDecode(request.body) as Map<String, dynamic>,
        });
        if (upsertStarted != null &&
            !upsertStarted!.isCompleted &&
            request.url.path.endsWith('/upsert')) {
          upsertStarted!.complete();
          await upsertResponse!.future;
        }
        if (noEffect && request.url.path.endsWith('/deactivate')) {
          return http.Response(
            '{"code":0,"data":{"processed":true,"installation_deactivated":false,"tokens_updated":0,"binding_cleared":false}}',
            200,
          );
        }
        if (missingInstallation && request.url.path.endsWith('/deactivate')) {
          return http.Response(
            '{"code":4001004,"message":"installation not found"}',
            404,
          );
        }
        if (corruptAfterRequest != null) {
          await corruptAfterRequest!.writeAsString('corrupt');
        }
        if (!tokenAccepted && request.url.path.endsWith('/upsert')) {
          return http.Response(
            '{"code":0,"data":{"token_accepted":false}}',
            200,
          );
        }
        if (logoutStarted != null &&
            !logoutStarted!.isCompleted &&
            request.url.path.endsWith('/deactivate')) {
          logoutStarted!.complete();
          await logoutResponse!.future;
        }
        if (rejectLogout && request.url.path.endsWith('/deactivate')) {
          return http.Response(
            '{"code":5000001,"message":"temporary error"}',
            500,
          );
        }
        return http.Response('{"code":0,"message":"ok"}', 200);
      }),
    );
  });

  tearDown(() async {
    for (final service in services) {
      service.dispose();
    }
    await SpUtil.getInstance();
    await SpUtil.clear();
    await ios.refresh.close();
    await ios.messages.close();
    await ios.taps.close();
    messenger.setMockMethodCallHandler(channel, null);
    await directory.delete(recursive: true);
  });

  PushKitSupportService make({
    String? version,
    String? build,
    String? Function()? userProvider,
  }) {
    final service = PushKitSupportService(
      config: PushKitSupportConfig(
        backendClient: backend,
        autoRequestPermission: false,
        installationIdPrefix: 'fixture',
        appVersionProvider: () => version,
        buildNumberProvider: () => build,
        currentUserIdProvider: userProvider ?? () => user,
      ),
    );
    services.add(service);
    return service;
  }

  test(
    'start migrates the old ID before registering, even without host initialization',
    () async {
      SharedPreferences.setMockInitialValues({
        'push.installation_id': 'my-existing-id',
      });
      await SpUtil.putString('push.installation_id', 'my-existing-id');
      final first = make()..start();
      await first.handleLoginStateChanged();
      await first.ready;
      expect(requests, isNotEmpty);
      expect(requests.map((body) => body['installation_id']).toSet(), {
        'my-existing-id',
      });
      await SpUtil.getInstance();
      await SpUtil.clear();
      final second = make()..start();
      await second.handleLoginStateChanged();
      await second.ready;
      expect(second.installationId, 'my-existing-id');
    },
  );

  Future<void> seedLegacy({bool stopped = false, bool pending = false}) async {
    await SpUtil.getInstance();
    await SpUtil.putString('push.installation_id', 'legacy-stable');
    await SpUtil.putString('push.cached_token_provider', 'apns');
    await SpUtil.putString('push.cached_token', 'untagged');
    await SpUtil.putString('push.cached_token_available', 'true');
    if (stopped) {
      await SpUtil.putString('push.installation_status', 'deactivated');
    }
    if (pending) {
      await SpUtil.putString('push.pending_deactivate_reason', 'logout');
      await SpUtil.putString('push.pending_deactivate_user_id', 'previous');
    }
  }

  bool isActivation(Map<String, dynamic> body) =>
      body['installation_status'] == 'active';
  bool isLogout(Map<String, dynamic> body) =>
      body['path'].toString().endsWith('/deactivate');
  Future<File> stateFile() async =>
      (await directory.list(recursive: true).where((f) => f is File).single)
          as File;

  test(
    'migration snapshots the initialized preferences before a host clear',
    () async {
      await seedLegacy(stopped: true, pending: true);
      final service = make()..start();
      await SpUtil.clear();
      await service.ready;
      expect(service.installationId, 'legacy-stable');
      expect(service.installationStatus, 'deactivated');
      expect(requests.single['installation_id'], 'legacy-stable');
      expect(requests.single['user_id'], 'previous');
      expect(isLogout(requests.single), isTrue);
    },
  );

  test(
    'restoring business preferences on another phone does not restore the migrated identity',
    () async {
      await seedLegacy(stopped: true, pending: true);
      await SpUtil.putString('other.business.value', 'keep');
      final original = make()..start();
      await original.ready;
      final restored = await Directory.systemTemp.createTemp(
        'push-restore-test',
      );
      try {
        expect(SpUtil.getString('other.business.value'), 'keep');
        expect(SpUtil.containsKey('push.cached_token'), isFalse);
        expect(SpUtil.containsKey('push.pending_deactivate_reason'), isFalse);
        messenger.setMockMethodCallHandler(
          channel,
          (call) async => restored.path,
        );
        ios.token = 'different-phone';
        requests.clear();
        final next = make()..start();
        await next.ready;
        expect(next.installationId, isNotEmpty);
        expect(next.installationId, isNot(original.installationId));
        expect(requests.any(isLogout), isFalse);
        expect(requests.last['push_token'], 'different-phone');
      } finally {
        await restored.delete(recursive: true);
      }
    },
  );

  for (final target in ['sandbox', 'production']) {
    test(
      'a login before the first matching $target refresh survives migration and a mismatched token',
      () async {
        await seedLegacy(stopped: true);
        ios.environment = target;
        ios.token = null;
        final service = make()..start();
        await service.ready;
        await service.handleLoginStateChanged();
        ios.token = 'wrong';
        ios.tokenEnvironment = target == 'sandbox' ? 'production' : 'sandbox';
        await service.fetchToken();
        expect(service.installationStatus, 'deactivated');
        expect(requests, isEmpty);
        final activated = Completer<void>();
        service.addListener(() {
          if (service.eventLog.any((m) => m.contains('token_refresh ->')) &&
              !activated.isCompleted) {
            activated.complete();
          }
        });
        ios.refresh.add(ios.result('matched', target));
        await activated.future.timeout(const Duration(seconds: 5));
        await service.syncRegistration();
        expect(requests, isNotEmpty);
        for (final body in requests) {
          expect(body['installation_id'], 'legacy-stable');
          expect(body['push_token'], 'matched');
          expect(body['apns_environment'], target);
        }
        expect(service.installationStatus, 'active');
        expect(
          service.eventLog.any(
            (m) => m.contains(
              'sync_success -> action=upsert reason=token_refresh_stream',
            ),
          ),
          isTrue,
        );
      },
    );
  }

  test(
    'another instance cannot reactivate a logged-out installation on sync, config reload or token rotation',
    () async {
      final a = make()..start();
      await a.ready;
      final b = make()..start();
      await b.ready;
      expect(b.installationId, a.installationId);
      await a.deactivateCurrentInstallation();
      requests.clear();
      await b.syncRegistration();
      ios.token = 'new-token';
      await b.fetchToken();
      await b.handleBackendConfigReady();
      expect(requests.where(isActivation), isEmpty);
      expect(b.installationStatus, 'deactivated');
      user = 'new-session';
      await b.handleLoginStateChanged();
      expect(requests.single['user_id'], 'new-session');
      expect(requests.single['push_token'], 'new-token');
      expect(a.installationStatus, 'active');
    },
  );

  test(
    'logout cancels an older login still fetching a token on a different instance',
    () async {
      final a = make()..start();
      await a.ready;
      final b = make()..start();
      await b.ready;
      requests.clear();
      ios.pending = Completer<PushTokenResult>();
      final login = b.handleLoginStateChanged();
      await ios.pendingStarted.future;
      await a.deactivateCurrentInstallation();
      ios.pending!.complete(ios.result('obsolete', 'production'));
      await login;
      await b.syncRegistration();
      expect(requests.where(isLogout), hasLength(1));
      expect(requests.where(isActivation), isEmpty);
    },
  );

  test(
    'a logout blocked by damaged storage survives recovery before any new active request',
    () async {
      final a = make()..start();
      await a.ready;
      final b = make()..start();
      await b.ready;
      final id = a.installationId;
      requests.clear();
      final file = await stateFile();
      final original = await file.readAsString();
      await file.writeAsString('incomplete');
      await a.deactivateCurrentInstallation();
      expect(a.lastError?.code, 'push_storage_unavailable');
      ios.token = 'rotated';
      await a.fetchToken();
      await b.syncRegistration();
      expect(requests, isEmpty);
      await file.writeAsString(original);
      await b.syncRegistration();
      a.start();
      await a.ready;
      expect(a.installationId, id);
      expect(isLogout(requests.single), isTrue);
      expect(a.installationStatus, 'deactivated');
      await a.handleLoginStateChanged();
      expect(requests.last['push_token'], 'rotated');
      expect(a.installationStatus, 'active');
    },
  );

  test(
    'sync after a transient startup failure also initializes the native plugin exactly once',
    () async {
      final blocker = await File('${directory.path}/file').create();
      messenger.setMockMethodCallHandler(channel, (call) async => blocker.path);
      ios.token = null;
      final service = make()..start();
      await service.ready;
      expect(service.lastError?.code, 'push_storage_unavailable');
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => directory.path,
      );
      await service.syncRegistration();
      service.start();
      await service.ready;
      expect(service.installationId, isNotEmpty);
      expect(ios.initCount, 1);
      expect(requests, isNotEmpty);
    },
  );

  test('a requested logout completes despite immediate disposal', () async {
    final service = make()..start();
    await service.ready;
    requests.clear();
    final operation = service.deactivateCurrentInstallation();
    services.remove(service);
    service.dispose();
    await operation;
    final next = make()..start();
    await next.ready;
    expect(isLogout(requests.single), isTrue);
    expect(next.installationStatus, 'deactivated');
  });

  test(
    'logout uses the original target, user and credential even when runtime providers change',
    () async {
      final service = make()..start();
      await service.ready;
      requests.clear();
      final deactivation = service.deactivateCurrentInstallation();
      app = 'nextApp';
      tenant = 'nextTenant';
      base = 'https://next.invalid';
      user = 'other';
      key = 'other-key';
      await deactivation;
      expect(
        requests.single['path'],
        '/v1/tenants/fixture/apps/app/installations/deactivate',
      );
      expect(requests.single['user_id'], 'user');
      expect(requests.single['host'], 'example.org');
      expect(requests.single['auth'], 'Bearer fixture-key');
      final state = await (await stateFile()).readAsString();
      expect(state, isNot(contains('fixture-key')));
      expect(state, isNot(contains('other-key')));
    },
  );

  test(
    'failed logout retries only in the original scope, independently of another app login',
    () async {
      final first = make()..start();
      await first.ready;
      rejectLogout = true;
      await first.deactivateCurrentInstallation();
      rejectLogout = false;
      requests.clear();
      app = 'next';
      user = 'other';
      final next = make()..start();
      await next.ready;
      await next.handleLoginStateChanged();
      expect(requests.any(isLogout), isFalse);
      expect(requests.last['path'], endsWith('/next/installations/upsert'));
      requests.clear();
      app = 'app';
      user = 'user';
      final original = make()..start();
      await original.ready;
      expect(isLogout(requests.single), isTrue);
      expect(
        requests.single['path'],
        endsWith('/app/installations/deactivate'),
      );
      expect(original.installationStatus, 'deactivated');
    },
  );

  test(
    'a change of scope during storage lookup cannot redirect reports or registration',
    () async {
      final gate = Completer<String>();
      messenger.setMockMethodCallHandler(channel, (call) => gate.future);
      final service = make()..start();
      const message = PushMessage(
        id: 'example',
        provider: 'apns',
        rawPayload: {'private': 'first'},
      );
      ios.messages.add(message);
      ios.taps.add(const PushTapEvent(message: message));
      await Future<void>.delayed(Duration.zero);
      tenant = 'other';
      app = 'next';
      user = 'new';
      gate.complete(directory.path);
      await service.ready;
      expect(
        requests.where((r) => r['path'].toString().contains('/other/')),
        isEmpty,
      );
      await service.handleBackendConfigReady();
      expect(
        requests.last['path'],
        endsWith('/other/apps/next/installations/upsert'),
      );
      expect(requests.last['user_id'], 'new');
    },
  );

  test(
    'an old login cannot register its token for a new app or user',
    () async {
      final service = make()..start();
      await service.ready;
      await service.deactivateCurrentInstallation();
      requests.clear();
      ios.pending = Completer<PushTokenResult>();
      final login = service.handleLoginStateChanged();
      await ios.pendingStarted.future;
      app = 'next';
      user = 'another';
      ios.pending!.complete(ios.result('old', 'production'));
      await login;
      expect(requests, isEmpty);
      ios.pending = null;
      ios.token = 'new';
      await service.handleLoginStateChanged();
      expect(requests.single['push_token'], 'new');
      expect(requests.single['user_id'], 'another');
      expect(requests.single['path'], endsWith('/next/installations/upsert'));
    },
  );

  test(
    'migrating a stopped installation pins its pending logout before the first app switch',
    () async {
      await seedLegacy(stopped: true, pending: true);
      final gate = Completer<String>();
      messenger.setMockMethodCallHandler(channel, (call) => gate.future);
      final service = make()..start();
      app = 'different';
      gate.complete(directory.path);
      await service.ready;
      await service.handleBackendConfigReady();
      expect(requests.any(isLogout), isFalse);
      expect(
        requests.last['path'],
        endsWith('/different/installations/upsert'),
      );
      app = 'app';
      requests.clear();
      await service.handleBackendConfigReady();
      expect(isLogout(requests.single), isTrue);
      expect(requests.single['user_id'], 'previous');
    },
  );

  test(
    'a temporary directory failure and preference clear do not lose the upgrade snapshot',
    () async {
      await seedLegacy(stopped: true, pending: true);
      final blocker = await File('${directory.path}/file').create();
      messenger.setMockMethodCallHandler(channel, (call) async => blocker.path);
      final service = make()..start();
      await service.ready;
      expect(service.lastError?.code, 'push_storage_unavailable');
      await SpUtil.clear();
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => directory.path,
      );
      service.start();
      await service.ready;
      expect(service.installationId, 'legacy-stable');
      expect(isLogout(requests.single), isTrue);
    },
  );

  test(
    'a deferred legacy logout completes before fetching the token for a new login',
    () async {
      await seedLegacy(stopped: true, pending: true);
      key = '';
      ios.token = null;
      final service = make()..start();
      await service.ready;
      key = 'fresh-credential';
      ios.token = 'current';
      final response = logoutResponse = Completer<void>();
      final started = logoutStarted = Completer<void>();
      final login = service.handleLoginStateChanged();
      await started.future.timeout(const Duration(seconds: 5));
      ios.token = 'after-logout';
      response.complete();
      await login;
      expect(requests.where(isLogout), hasLength(1));
      expect(requests.last['push_token'], 'after-logout');
      expect(requests.last['user_id'], 'user');
      expect(service.installationStatus, 'active');
    },
  );

  test(
    'a missing server installation cannot permanently block the next login',
    () async {
      final service = make()..start();
      await service.ready;
      missingInstallation = true;
      await service.deactivateCurrentInstallation();
      requests.clear();
      await service.handleLoginStateChanged();
      expect(service.installationStatus, 'active');
      expect(requests.last['push_token'], 'initial');
    },
  );

  test(
    'no login or user binding with a cleared current user after logout',
    () async {
      final service = make()..start();
      await service.ready;
      await service.deactivateCurrentInstallation();
      requests.clear();
      user = null;
      await service.handleLoginStateChanged();
      await service.handleBackendConfigReady();
      await service.fetchToken();
      expect(requests, isEmpty);
      expect(service.installationStatus, 'deactivated');
    },
  );

  test(
    'login before runtime config is available can activate only after matching credentials arrive',
    () async {
      await seedLegacy(stopped: true);
      key = '';
      app = '';
      final service = make()..start();
      await service.ready;
      await service.handleLoginStateChanged();
      expect(requests, isEmpty);
      app = 'app';
      key = 'restored-key';
      await service.handleBackendConfigReady();
      expect(requests.single['auth'], 'Bearer restored-key');
      expect(requests.single['installation_id'], 'legacy-stable');
      expect(requests.single['push_token'], 'initial');
      expect(service.installationStatus, 'active');
    },
  );

  test(
    'server rejection of an outdated cached token keeps reactivation pending',
    () async {
      final service = make()..start();
      await service.ready;
      await service.deactivateCurrentInstallation();
      tokenAccepted = false;
      ios.offline = true;
      await service.handleLoginStateChanged();
      expect(service.installationStatus, 'deactivated');
      expect(service.lastSyncAction, 'deactivate:logout');
      tokenAccepted = true;
      ios.offline = false;
      ios.token = 'new';
      await service.fetchToken();
      expect(requests.last['push_token'], 'new');
      expect(service.installationStatus, 'active');
    },
  );

  test(
    'old service cannot rebind a previous user after a different instance signs in',
    () async {
      final old = make(userProvider: () => 'previous')..start();
      await old.ready;
      await old.deactivateCurrentInstallation();
      final current = make()..start();
      await current.ready;
      await current.handleLoginStateChanged();
      expect(requests.last['user_id'], 'user');
      requests.clear();
      await old.fetchToken();
      await old.syncRegistration();
      expect(requests, isEmpty);
    },
  );

  test(
    'a stale signed-environment cache is never used on a later login',
    () async {
      final original = make()..start();
      await original.ready;
      await original.deactivateCurrentInstallation();
      requests.clear();
      ios.environment = 'sandbox';
      ios.tokenEnvironment = 'sandbox';
      ios.token = null;
      final service = make()..start();
      await service.ready;
      await service.handleLoginStateChanged();
      expect(requests, isEmpty);
      ios.token = 'signed-sandbox';
      await service.fetchToken();
      expect(requests.single['apns_environment'], 'sandbox');
      expect(requests.single['push_token'], 'signed-sandbox');
      expect(service.installationId, original.installationId);
    },
  );

  test(
    'a token fetch started before another instance rotates cannot overwrite the new token',
    () async {
      final a = make()..start();
      await a.ready;
      final b = make()..start();
      await b.ready;
      requests.clear();
      final previous = ios.pending = Completer<PushTokenResult>();
      final fetch = a.fetchToken();
      await ios.pendingStarted.future;
      ios.pending = null;
      ios.token = 'latest';
      await b.fetchToken();
      previous.complete(ios.result('obsolete', 'production'));
      await fetch;
      await a.syncRegistration();
      expect(requests.map((r) => r['push_token']).toSet(), {'latest'});
    },
  );

  test(
    'a failed write after the HTTP response is not logged as a successful sync',
    () async {
      final service = make()..start();
      await service.ready;
      final file = await stateFile();
      corruptAfterRequest = file;
      await service.syncRegistration(reason: 'corrupt-after-request');
      expect(service.lastError?.code, 'push_storage_unavailable');
      expect(service.lastSyncAction, isNot('upsert:corrupt-after-request'));
      expect(
        service.eventLog.any(
          (e) => e.contains(
            'sync_success -> action=upsert reason=corrupt-after-request',
          ),
        ),
        isFalse,
      );
      requests.clear();
      await service.syncRegistration();
      expect(requests, isEmpty);
    },
  );

  test(
    'clearing configuration cannot use the last scope written by a different service for logout',
    () async {
      final original = make()..start();
      await original.ready;
      app = 'second';
      final other = make()..start();
      await other.ready;
      requests.clear();
      app = '';
      key = '';
      await original.deactivateCurrentInstallation();
      expect(requests, isEmpty);
      app = 'second';
      key = 'second-key';
      await other.syncRegistration();
      expect(requests.where(isLogout), isEmpty);
      expect(other.installationStatus, 'active');
      app = 'app';
      key = 'restored-key';
      requests.clear();
      await original.handleBackendConfigReady();
      expect(isLogout(requests.single), isTrue);
      expect(
        requests.single['path'],
        endsWith('/app/installations/deactivate'),
      );
      expect(requests.single['auth'], 'Bearer restored-key');
    },
  );

  test(
    'logout invalidates a reactivation waiting on an earlier deactivate response',
    () async {
      final a = make()..start();
      await a.ready;
      final b = make()..start();
      await b.ready;
      rejectLogout = true;
      await a.deactivateCurrentInstallation();
      rejectLogout = false;
      requests.clear();
      final response = logoutResponse = Completer<void>();
      final begin = logoutStarted = Completer<void>();
      final reactivation = a.handleLoginStateChanged();
      await begin.future.timeout(const Duration(seconds: 5));
      final stop = b.deactivateCurrentInstallation();
      response.complete();
      await Future.wait([reactivation, stop]);
      expect(requests.where(isActivation), isEmpty);
      expect(a.installationStatus, 'deactivated');
      expect(b.installationStatus, 'deactivated');
    },
  );

  test(
    'a scoped activation cancelled by a different login cannot resume on a later switch back',
    () async {
      await seedLegacy(stopped: true);
      ios.token = null;
      final service = make()..start();
      await service.ready;
      await service.handleLoginStateChanged();
      app = 'second';
      await service.handleLoginStateChanged();
      app = 'app';
      ios.token = 'late';
      requests.clear();
      await service.fetchToken();
      expect(requests, isEmpty);
      expect(service.installationStatus, 'deactivated');
      await service.handleLoginStateChanged();
      expect(requests.single['push_token'], 'late');
    },
  );

  test(
    'simultaneous starts, login and manual sync share a durable ID',
    () async {
      final one = make()..start();
      final two = make()..start();
      expect(one.installationId, isEmpty);
      await Future.wait([
        one.ready,
        two.ready,
        one.syncRegistration(),
        two.handleLoginStateChanged(),
      ]);
      expect(one.installationId, startsWith('fixture-'));
      expect(requests.map((r) => r['installation_id']).toSet(), {
        one.installationId,
      });
      await one.deactivateCurrentInstallation();
      await one.handleLoginStateChanged();
      await SpUtil.clear();
      final restarted = make()..start();
      await restarted.ready;
      expect(restarted.installationId, one.installationId);
      expect(restarted.installationStatus, 'active');
      expect(requests.last['push_token'], 'initial');
    },
  );

  test(
    'unwritable storage sends no registration and can retry without an app restart',
    () async {
      final blocker = await File('${directory.path}/blocked').create();
      messenger.setMockMethodCallHandler(channel, (call) async => blocker.path);
      final service = make()..start();
      await service.ready;
      await service.syncRegistration();
      await service.handleLoginStateChanged();
      await service.deactivateCurrentInstallation();
      expect(requests, isEmpty);
      expect(service.installationId, isEmpty);
      expect(service.lastError?.code, 'push_storage_unavailable');
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => directory.path,
      );
      service.start();
      await service.ready;
      expect(service.installationId, isNotEmpty);
      expect(requests.last['installation_id'], service.installationId);
      expect(service.lastError, isNull);
    },
  );

  test(
    'no network or transient ID while storage is pending, including disposal',
    () async {
      final gate = Completer<String>();
      messenger.setMockMethodCallHandler(channel, (call) => gate.future);
      final service = make()..start();
      final sync = service.syncRegistration();
      await Future<void>.delayed(Duration.zero);
      expect(requests, isEmpty);
      expect(service.installationId, isEmpty);
      services.remove(service);
      service.dispose();
      gate.complete(directory.path);
      await Future.wait([service.ready, sync]);
      expect(requests, isEmpty);
    },
  );

  for (final env in ['production', 'sandbox']) {
    test(
      '$env accompanies only APNs upserts, including refresh and login',
      () async {
        ios.environment = ios.tokenEnvironment = env;
        final service = make()..start();
        await service.ready;
        await service.handleLoginStateChanged();
        await service.handleBackendConfigReady();
        final done = Completer<void>();
        service.addListener(() {
          if (service.lastSyncAction == 'upsert:token_refresh_stream' &&
              !service.isSyncing &&
              !done.isCompleted) {
            done.complete();
          }
        });
        ios.refresh.add(ios.result('rotated', env));
        await done.future.timeout(const Duration(seconds: 5));
        expect(requests.last['push_token'], 'rotated');
        await service.refreshPlatformInfo(syncAfterRefresh: true);
        expect(requests.last['path'], endsWith('/installations/status'));
        for (final request in requests) {
          expect(request['app_version'], '1.2.3');
          expect(request['build_number'], '51');
          if (request['push_token'] != null) {
            expect(request['path'], endsWith('/installations/upsert'));
            expect(request['apns_environment'], env);
          } else {
            expect(request, isNot(contains('apns_environment')));
          }
        }
      },
    );

    test(
      '$env caches work offline only for the same signed environment',
      () async {
        ios.environment = ios.tokenEnvironment = env;
        final service = make()..start();
        await service.ready;
        ios.offline = true;
        requests.clear();
        final warm = make()..start();
        await warm.ready;
        expect(requests.single['push_token'], 'initial');
        expect(requests.single['apns_environment'], env);
        requests.clear();
        final other = env == 'sandbox' ? 'production' : 'sandbox';
        ios.environment = other;
        final switched = make()..start();
        await switched.ready;
        await switched.handleLoginStateChanged();
        await switched.syncRegistration();
        expect(switched.tokenResult, isNull);
        expect(requests, isEmpty);
        ios.offline = false;
        ios.token = 'new';
        ios.tokenEnvironment = other;
        await switched.fetchToken();
        expect(requests.single['push_token'], 'new');
        expect(requests.single['apns_environment'], other);
        expect(requests.single['installation_id'], service.installationId);
      },
    );
  }

  test('legacy untagged APNs cache is never relabelled', () async {
    await SpUtil.getInstance();
    await SpUtil.putString('push.cached_token_provider', 'apns');
    await SpUtil.putString('push.cached_token', 'old');
    await SpUtil.putString('push.cached_token_available', 'true');
    ios.offline = true;
    final service = make()..start();
    await service.ready;
    await service.handleLoginStateChanged();
    expect(
      requests,
      isEmpty,
      reason:
          'Avoid rebinding an old APNs token before the signed app confirms its environment',
    );
    expect(service.tokenResult, isNull);
    ios.offline = false;
    await service.fetchToken();
    expect(requests.last['push_token'], 'initial');
    expect(requests.last['apns_environment'], 'production');
  });

  test(
    'unknown or conflicting APNs environments never fall back to a default',
    () async {
      ios.environment = null;
      final service = make()..start();
      await service.ready;
      expect(requests, isEmpty);
      ios.environment = 'sandbox';
      for (final invalid in [null, 'production', 'UNKNOWN']) {
        ios.tokenEnvironment = invalid;
        await service.fetchToken();
        await service.syncRegistration();
        expect(requests, isEmpty);
        expect(service.lastError?.code, 'apns_environment_mismatch');
      }
      ios.tokenEnvironment = 'sandbox';
      await service.fetchToken();
      expect(requests.single['apns_environment'], 'sandbox');
    },
  );

  test(
    'explicit app metadata takes precedence and blank fields fall back independently',
    () async {
      final custom = make(version: 'custom', build: '99')..start();
      await custom.ready;
      expect(requests.last['app_version'], 'custom');
      expect(requests.last['build_number'], '99');
      final partial = make(version: ' ', build: '100')..start();
      await partial.ready;
      expect(requests.last['app_version'], '1.2.3');
      expect(requests.last['build_number'], '100');
    },
  );
  test(
    'existing damaged storage never creates a replacement identity',
    () async {
      final service = make()..start();
      await service.ready;
      final entries = await directory
          .list(recursive: true)
          .where((f) => f is File)
          .toList();
      await (entries.single as File).writeAsString('truncated', flush: true);
      requests.clear();
      final restarted = make()..start();
      await restarted.ready;
      expect(restarted.installationId, isEmpty);
      expect(restarted.lastError?.code, 'push_storage_unavailable');
      expect(requests, isEmpty);
    },
  );

  test('a late token fetch cannot overwrite a newer refresh event', () async {
    final service = make()..start();
    await service.ready;
    requests.clear();
    ios.pending = Completer<PushTokenResult>();
    final stale = service.fetchToken();
    await ios.pendingStarted.future;
    final received = Completer<void>();
    service.addListener(() {
      if (service.lastSyncAction == 'upsert:token_refresh_stream' &&
          !service.isSyncing &&
          !received.isCompleted) {
        received.complete();
      }
    });
    ios.refresh.add(ios.result('rotated', 'production'));
    await received.future.timeout(const Duration(seconds: 5));
    ios.pending!.complete(ios.result('obsolete', 'production'));
    await stale;
    expect(service.tokenResult?.token, 'rotated');
    expect(requests.single['push_token'], 'rotated');
  });

  test(
    'changing the running environment suppresses an in-memory token',
    () async {
      final service = make()..start();
      await service.ready;
      requests.clear();
      ios.environment = 'sandbox';
      await service.refreshPlatformInfo(syncAfterRefresh: true);
      await service.handleBackendConfigReady();
      expect(service.tokenResult, isNull);
      expect(requests, isEmpty);
      ios.token = 'sandbox-rotated';
      ios.tokenEnvironment = 'sandbox';
      await service.fetchToken();
      expect(requests.single['apns_environment'], 'sandbox');
      expect(requests.single['push_token'], 'sandbox-rotated');
    },
  );

  test(
    'a failed logout cannot deactivate the next successful login on restart',
    () async {
      final service = make()..start();
      await service.ready;
      rejectLogout = true;
      await service.deactivateCurrentInstallation();
      expect(service.installationStatus, 'deactivated');
      rejectLogout = false;
      await service.handleLoginStateChanged();
      expect(service.installationStatus, 'active');
      requests.clear();
      final next = make()..start();
      await next.ready;
      expect(
        requests.any((r) => r['path'].toString().endsWith('/deactivate')),
        isFalse,
      );
    },
  );
  test(
    'early delivery and tap reports wait for the same persisted installation',
    () async {
      final gate = Completer<String>();
      messenger.setMockMethodCallHandler(channel, (call) => gate.future);
      final service = make()..start();
      const message = PushMessage(id: 'fixture-message', provider: 'apns');
      ios.messages.add(message);
      ios.messages.add(message);
      ios.taps.add(const PushTapEvent(message: message));
      await Future<void>.delayed(Duration.zero);
      expect(requests, isEmpty);
      gate.complete(directory.path);
      await service.ready;
      final events = requests
          .where((r) => r['message_id'] == message.id)
          .toList();
      expect(events, hasLength(2));
      expect(
        events.map((e) => e['path']),
        unorderedEquals([
          '/v1/tenants/fixture/apps/app/events/delivered',
          '/v1/tenants/fixture/apps/app/events/open',
        ]),
      );
      for (final event in events) {
        expect(event['installation_id'], service.installationId);
        expect(event, isNot(contains('apns_environment')));
        expect(event, isNot(contains('push_token')));
      }
    },
  );
  void release(PushKitSupportService svc) {
    services.remove(svc);
    svc.dispose();
  }

  test('failed early storage logout then replace instance', () async {
    final original = make()..start();
    await original.ready;
    final id = original.installationId;
    release(original);
    requests.clear();
    final blocker = await File('${directory.path}/blocker').create();
    messenger.setMockMethodCallHandler(channel, (call) async => blocker.path);
    final a = make()..start();
    await a.ready;
    await a.deactivateCurrentInstallation();
    final code = a.lastError?.code;
    release(a);
    user = null;
    messenger.setMockMethodCallHandler(channel, (call) async => directory.path);
    final b = make()..start();
    await b.ready;

    expect(code, 'push_storage_unavailable');
    expect(b.installationId, id);
    expect(requests.where(isLogout), hasLength(1));
    expect(requests.where(isActivation), isEmpty);
  });

  test('absent runtime address at logout then different app config', () async {
    final original = make()..start();
    await original.ready;
    release(original);
    base = '';
    final a = make()..start();
    await a.ready;
    requests.clear();
    await a.deactivateCurrentInstallation();
    tenant = 'tenant-b';
    app = 'app-b';
    base = 'https://b.invalid';
    key = 'b';
    await a.handleBackendConfigReady();

    expect(requests.where(isLogout), isEmpty);
    requests.clear();
    tenant = 'fixture';
    app = 'app';
    base = 'https://example.org';
    key = 'original';
    await a.handleBackendConfigReady();
    expect(isLogout(requests.single), isTrue);
    expect(requests.single['user_id'], 'user');
  });

  test('incomplete login should not wake a different app', () async {
    final b = make()..start();
    await b.ready;
    await b.deactivateCurrentInstallation();
    requests.clear();

    tenant = 'tenant-A';
    app = 'app-A';
    base = '';
    await b.handleLoginStateChanged();
    tenant = 'fixture';
    app = 'app';
    base = 'https://example.org';
    await b.handleBackendConfigReady();

    expect(requests.where(isActivation), isEmpty);
  });

  test('stale service logs out after another account login', () async {
    final old = make(userProvider: () => 'old')..start();
    await old.ready;
    final current = make()..start();
    await current.ready;
    await current.handleLoginStateChanged();
    requests.clear();
    noEffect = true;
    await old.deactivateCurrentInstallation();
    noEffect = false;
    await current.fetchToken();
    await current.syncRegistration();

    expect(requests.where(isLogout), isEmpty);
    expect(requests.any(isActivation), isTrue);
    expect(current.installationStatus, 'active');
  });

  test('logout alias spelling', () async {
    final service = make()..start();
    await service.ready;
    await service.deactivateCurrentInstallation();

    requests.clear();
    base = 'https://EXAMPLE.ORG:443';
    user = null;
    await service.handleBackendConfigReady();

    expect(requests.where(isActivation), isEmpty);
  });

  test('login when storage temporarily damaged', () async {
    final service = make()..start();
    await service.ready;
    await service.deactivateCurrentInstallation();
    final file = await stateFile();
    final content = await file.readAsString();
    await file.writeAsString('invalid');
    requests.clear();
    user = 'fresh';
    await service.handleLoginStateChanged();
    final code = service.lastError?.code;
    expect(code, 'push_storage_unavailable');
    await file.writeAsString(content);
    ios.token = 'fresh';
    service.start();
    await service.ready;
    await service.fetchToken();
    await service.syncRegistration();

    expect(requests.isNotEmpty, isTrue);
    expect(
      requests.every(
        (r) =>
            r['user_id'] == 'fresh' &&
            r['push_token'] == 'fresh' &&
            isActivation(r),
      ),
      isTrue,
    );
  });

  test('token invalid and provider rotates', () async {
    final service = make()..start();
    await service.ready;
    noEffect = true;
    await service.deactivateCurrentInstallation(reason: 'token_invalid');
    expect(requests.last['reason'], 'token_invalid');
    expect(service.installationStatus, 'active');
    expect(service.lastSyncAction, 'deactivate:token_invalid');
    requests.clear();
    await service.fetchToken();
    await service.syncRegistration();
    expect(requests, isEmpty);
    ios.token = 'new-valid-token';
    await service.fetchToken();
    await service.handleBackendConfigReady();
    expect(requests, isNotEmpty);
    expect(
      requests.every(
        (r) => r['push_token'] == 'new-valid-token' && isActivation(r),
      ),
      isTrue,
    );
  });

  test('environment switch plus equivalent URL', () async {
    final prod = make()..start();
    await prod.ready;
    final id = prod.installationId;
    release(prod);
    requests.clear();
    ios.environment = 'sandbox';
    ios.token = null;
    ios.tokenEnvironment = 'sandbox';
    base = 'https://EXAMPLE.ORG';
    user = 'sandbox-account';
    final sandbox = make()..start();
    await sandbox.ready;
    expect(sandbox.installationId, id);

    expect(requests, isEmpty);
  });

  test('failed migration restarted by another service', () async {
    await seedLegacy(stopped: true, pending: true);
    final blocker = await File('${directory.path}/file').create();
    messenger.setMockMethodCallHandler(channel, (call) async => blocker.path);
    final a = make()..start();
    await a.ready;
    await a.deactivateCurrentInstallation();
    await SpUtil.clear();
    messenger.setMockMethodCallHandler(channel, (call) async => directory.path);
    final b = make()..start();
    await b.ready;
    expect(requests.where(isActivation), isEmpty);
    expect(requests.single['installation_id'], 'legacy-stable');
    a.start();
    await a.ready;

    expect(b.installationId, 'legacy-stable');
  });

  test(
    'pending logout of tenant A cannot block writing tenant B logout',
    () async {
      final a = make()..start();
      await a.ready;
      app = 'different';
      final b = make()..start();
      await b.ready;
      final file = await stateFile();
      requests.clear();
      final response = logoutResponse = Completer<void>();
      final begin = logoutStarted = Completer<void>();
      app = 'app';
      final pending = a.deactivateCurrentInstallation();
      await begin.future.timeout(const Duration(seconds: 2));
      app = 'different';
      final blocked = b.deactivateCurrentInstallation();
      try {
        await blocked.timeout(const Duration(seconds: 3));
        final state = jsonDecode(await file.readAsString()) as Map;
        final entry = state.entries.firstWhere(
          (e) =>
              e.key.toString().endsWith('/different#push.installation_status'),
        );
        expect(entry.value, 'deactivated');
        expect(requests.where(isLogout), hasLength(2));
      } finally {
        response.complete();
        await pending;
      }
    },
  );

  test('no-op stale server response retains saved logout', () async {
    final a = make()..start();
    await a.ready;
    requests.clear();
    noEffect = true;
    await a.deactivateCurrentInstallation();
    noEffect = false;
    final content = jsonDecode(await (await stateFile()).readAsString()) as Map;
    final saved = content.keys.any(
      (k) => k.toString().endsWith('push.pending_deactivate_reason'),
    );
    expect(a.lastError?.code, 'push_deactivate_unconfirmed');
    expect(a.lastSyncAction, isNot('deactivate:logout'));
    release(a);
    requests.clear();
    final b = make()..start();
    await b.ready;

    expect(saved, isTrue);
    expect(isLogout(requests.single), isTrue);
    expect(b.installationStatus, 'deactivated');
  });

  test('an upgrade leaves only ID and stop state usable by 0.8', () async {
    await seedLegacy(stopped: true, pending: true);
    final service = make()..start();
    await service.ready;
    expect(SpUtil.getString('push.installation_id'), service.installationId);
    expect(SpUtil.getString('push.installation_status'), 'deactivated');
    expect(SpUtil.containsKey('push.pending_deactivate_reason'), isFalse);
    expect(SpUtil.containsKey('push.cached_token'), isFalse);
    await service.handleLoginStateChanged();
    expect(SpUtil.getString('push.installation_status'), 'active');
    await service.deactivateCurrentInstallation();
    expect(SpUtil.getString('push.installation_status'), 'deactivated');
  });

  Future<void> waitForEvent(PushKitSupportService service, String entry) async {
    final done = Completer<void>();
    void check() {
      if (!done.isCompleted && service.eventLog.any((e) => e.contains(entry))) {
        done.complete();
      }
    }

    service.addListener(check);
    try {
      check();
      await done.future.timeout(const Duration(seconds: 3));
    } finally {
      service.removeListener(check);
    }
  }

  test('a late tap cannot leak a previous app payload after restart', () async {
    final a = make()..start();
    await a.ready;
    const message = PushMessage(
      id: 'server-id-A',
      provider: 'apns',
      rawPayload: {'private-origin': 'tenant-a'},
    );
    ios.messages.add(message);
    await waitForEvent(a, 'delivered_reported');
    release(a);
    tenant = 'tenant-b';
    app = 'app-b';
    base = 'https://b.invalid';
    user = 'bob';
    final b = make()..start();
    await b.ready;
    requests.clear();
    ios.taps.add(const PushTapEvent(message: message));
    await waitForEvent(b, 'open_');
    expect(requests, isEmpty);
    expect(
      await (await stateFile()).readAsString(),
      isNot(contains('private-origin')),
    );
  });
  test('old taps and unknown taps cannot pass a user switch', () async {
    final a = make()..start();
    await a.ready;
    const message = PushMessage(id: 'old-message', provider: 'apns');
    ios.messages.add(message);
    await waitForEvent(a, 'delivered_reported');
    user = 'fresh';
    await a.handleLoginStateChanged();
    requests.clear();
    ios.taps.add(const PushTapEvent(message: message));
    await waitForEvent(a, 'open_');
    ios.taps.add(
      const PushTapEvent(
        message: PushMessage(id: 'unknown', provider: 'apns'),
      ),
    );
    await waitForEvent(a, 'id=unknown');
    await a.syncRegistration();
    expect(requests.where((r) => r.containsKey('message_id')), isEmpty);
  });

  test(
    'a slow upsert cannot delay local logout or restore its active status',
    () async {
      final service = make()..start();
      await service.ready;
      final gate = upsertResponse = Completer<void>();
      final begin = upsertStarted = Completer<void>();
      final active = service.syncRegistration(reason: 'late');
      await begin.future.timeout(const Duration(seconds: 3));
      final stopped = service.deactivateCurrentInstallation();
      final store = await PushInstallationStore.open(
        'fixture',
        backend.config.target,
        Future.value({}),
      );
      try {
        await store.refresh(backend.config.target);
        expect(
          store.read(backend.config.target.scope, 'push.installation_status'),
          'deactivated',
        );
      } finally {
        gate.complete();
        await Future.wait([active, stopped]);
      }
      expect(service.installationStatus, 'deactivated');
      expect(service.lastSyncAction, 'deactivate:logout');
    },
  );

  test('a response cannot undo another engine’s committed logout', () async {
    final service = make()..start();
    await service.ready;
    final target = backend.config.target;
    final store = await PushInstallationStore.open(
      'fixture',
      target,
      Future.value({}),
    );
    final gate = upsertResponse = Completer<void>();
    final begin = upsertStarted = Completer<void>();
    final active = service.syncRegistration(reason: 'late');
    await begin.future.timeout(const Duration(seconds: 3));
    try {
      // Bypass the service queue, as another engine would.
      await store.stop(
        PushStop(
          target,
          user,
          'logout',
          DateTime.now().toUtc().toIso8601String(),
          1,
        ),
      );
    } finally {
      gate.complete();
      await active;
    }
    expect(service.lastSyncAction, isNot('upsert:late'));
    requests.clear();
    await service.fetchToken();
    expect(requests.where(isActivation), isEmpty);
    expect(requests.where(isLogout), hasLength(1));
    expect(service.installationStatus, 'deactivated');
  });

  test(
    'incomplete logout without a known target never blocks a configured app',
    () async {
      base = '';
      tenant = '';
      app = '';
      final service = make()..start();
      await service.ready;
      await service.deactivateCurrentInstallation();
      expect(service.lastError?.code, 'push_target_unresolved');
      base = 'https://other.invalid';
      tenant = 'other';
      app = 'separate';
      final other = make()..start();
      await other.ready;
      expect(requests.where(isLogout), isEmpty);
      expect(requests.any(isActivation), isTrue);
    },
  );

  test(
    'a no-op logout stays pending until a newer explicit login is accepted',
    () async {
      final service = make()..start();
      await service.ready;
      noEffect = true;
      await service.deactivateCurrentInstallation();
      user = 'next';
      tokenAccepted = false;
      await service.handleLoginStateChanged();
      expect(service.installationStatus, 'deactivated');
      expect(service.lastError?.code, 'push_deactivate_unconfirmed');
      tokenAccepted = true;
      await service.fetchToken();
      expect(service.installationStatus, 'active');
      expect(service.lastError, isNull);
      expect(requests.last['user_id'], 'next');
    },
  );

  test(
    'a rollback mirror can be rebuilt after clear and cannot export pending logout',
    () async {
      final service = make()..start();
      await service.ready;
      final id = service.installationId;
      await SpUtil.clear();
      expect(await service.prepareForRollback(), isTrue);
      expect(SpUtil.getString('push.installation_id'), id);
      expect(SpUtil.getString('push.installation_status'), 'active');
      rejectLogout = true;
      await service.deactivateCurrentInstallation();
      expect(await service.prepareForRollback(), isFalse);
      rejectLogout = false;
      await service.syncRegistration();
      await SpUtil.clear();
      expect(await service.prepareForRollback(), isTrue);
      expect(SpUtil.getString('push.installation_id'), id);
      expect(SpUtil.getString('push.installation_status'), 'deactivated');
    },
  );

  test(
    'a 0.8 rollback is refused for Sandbox and multiple backend applications',
    () async {
      ios.environment = ios.tokenEnvironment = 'sandbox';
      final service = make()..start();
      await service.ready;
      expect(await service.prepareForRollback(), isFalse);
      ios.environment = ios.tokenEnvironment = 'production';
      ios.token = 'production';
      await service.fetchToken();
      app = 'other';
      await service.handleBackendConfigReady();
      expect(await service.prepareForRollback(), isFalse);
    },
  );

  test(
    'legacy positional identity and alias migrate without activating the app',
    () async {
      const alias = 'https://EXAMPLE.ORG:443/v1/tenants/fixture/apps/app';
      const scope = 'https://example.org/v1/tenants/fixture/apps/app';
      final file = await File(
        '${directory.path}/push-kit-v1/state.json',
      ).create(recursive: true);
      await file.writeAsString(
        jsonEncode({
          'push.installation_id': 'old',
          '$alias#identity': jsonEncode([
            tenant,
            app,
            user,
            'apns',
            'old',
            'production',
          ]),
          '$alias#push.installation_status': 'deactivated',
          '$scope#push.installation_status': 'active',
        }),
      );
      final service = make()..start();
      await service.ready;
      expect(service.installationId, 'old');
      expect(requests, isEmpty);
      final state = jsonDecode(await file.readAsString()) as Map;
      final identity = jsonDecode(state['$scope#identity']) as Map;
      expect(identity['version'], 1);
      expect(identity['environment'], 'production');
      expect(state.containsKey('$alias#identity'), isFalse);
      expect(service.installationStatus, 'deactivated');
    },
  );

  test(
    'a malformed identity cannot publish a new ID or a registration',
    () async {
      final file = await File(
        '${directory.path}/push-kit-v1/state.json',
      ).create(recursive: true);
      final broken = jsonEncode({
        'push.installation_id': 'existing',
        'identity': jsonEncode([tenant]),
      });
      await file.writeAsString(broken);
      final service = make()..start();
      await service.ready;
      expect(service.lastError?.code, 'push_storage_unavailable');
      expect(await file.readAsString(), broken);
      expect(requests, isEmpty);
    },
  );

  test('an unscoped preview identity stays with its tenant and app', () async {
    final file = await File(
      '${directory.path}/push-kit-v1/state.json',
    ).create(recursive: true);
    await file.writeAsString(
      jsonEncode({
        'push.installation_id': 'old',
        'identity': jsonEncode([
          tenant,
          app,
          user,
          'apns',
          'old',
          'production',
        ]),
        'push.installation_status': 'deactivated',
        'push.pending_deactivate_reason': 'logout',
      }),
    );
    tenant = 'other';
    final service = make()..start();
    await service.ready;
    expect(requests.where(isLogout), isEmpty);
    tenant = 'fixture';
    requests.clear();
    await service.handleBackendConfigReady();
    expect(isLogout(requests.single), isTrue);
    expect(requests.single['path'], contains('/fixture/apps/app/'));
  });

  test(
    'token invalidation never targets a previous APNs environment',
    () async {
      final production = make()..start();
      await production.ready;
      release(production);
      requests.clear();
      ios.token = null;
      ios.environment = ios.tokenEnvironment = 'sandbox';
      final sandbox = make()..start();
      await sandbox.ready;
      await sandbox.deactivateCurrentInstallation(reason: 'token_invalid');
      expect(requests, isEmpty);
      ios.token = 'signed-test';
      await sandbox.fetchToken();
      expect(requests.single['apns_environment'], 'sandbox');
      expect(requests.single['push_token'], 'signed-test');
    },
  );

  test(
    'unattributed notifications are not forwarded between two active apps',
    () async {
      final service = make()..start();
      await service.ready;
      app = 'next';
      await service.handleBackendConfigReady();
      requests.clear();
      ios.messages.add(
        const PushMessage(
          id: 'unknown-origin',
          provider: 'apns',
          rawPayload: {'private': 'a'},
        ),
      );
      await waitForEvent(service, 'delivered_');
      expect(requests, isEmpty);
    },
  );
}
