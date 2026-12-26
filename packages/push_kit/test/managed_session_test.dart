import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:push_kit/push_kit.dart';
import 'package:push_kit/push_kit_support.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sp_util/sp_util.dart';

import 'fixtures/ios_platform.dart';

class _LockedKeys extends MapView<String, String> {
  _LockedKeys() : super(<String, String>{});
  bool locked = true;
  @override
  String? remove(Object? key) {
    if (locked) throw PlatformException(code: 'locked');
    return super.remove(key);
  }
}

class _PausedMirror extends InMemorySharedPreferencesStore {
  _PausedMirror() : super.withData({});
  final saving = Completer<void>();
  final proceed = Completer<void>();
  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (!saving.isCompleted) saving.complete();
    await proceed.future;
    return super.setValue(valueType, key, value);
  }
}

class _FailedMirror extends InMemorySharedPreferencesStore {
  _FailedMirror() : super.withData({});
  @override
  Future<bool> setValue(String valueType, String key, Object value) async =>
      false;
}

typedef Body = Map<String, dynamic>;
typedef Answer = FutureOr<http.Response> Function(String, Body);

http.Response success(Body data) =>
    http.Response(jsonEncode({'code': 0, 'data': data}), 200);

Body applied(Body request, int version) => {
  'installation_id': request['installation_id'],
  'result': 'applied',
  'binding_version': version,
  'registered': true,
  'user_bound': request['user_id'] != null,
  'token_accepted': request['push_token'] != null,
};

Future<void> until(bool Function() done) async {
  for (var i = 0; i < 100 && !done(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(done(), isTrue);
}

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const channel = MethodChannel(PushKitChannels.method);
  late Directory dir;
  late TestIosPlatform ios;
  late ValueNotifier<PushSession> session;
  late PushBackendClient backend;
  late Answer answer;
  late List<({String path, Body data})> calls;
  late List<PushKitSupportService> services;
  late List<MethodCall> native;
  late List<String?> shown, tapped;
  late String? url, key;
  late String app;
  String? requiredKey;
  var emptyOrigin = false;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('push-sessions-');
    native = [];
    shown = [];
    tapped = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getPushStorageDirectory') return dir.path;
      native.add(call);
      return null;
    });
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    await SpUtil.getInstance();
    await SpUtil.clear();
    services = [];
    ios = TestIosPlatform();
    PushKitPlatform.instance = ios;
    session = ValueNotifier(const PushSession.user('alice'));
    url = 'https://push.test';
    key = 'ingest-demo';
    requiredKey = null;
    emptyOrigin = false;
    app = 'orders';
    calls = [];
    answer = (path, data) => success(applied(data, 1));
    backend = PushBackendClient(
      config: PushBackendConfig.runtime(
        baseUrlProvider: () => url,
        tenantIdProvider: () => emptyOrigin ? null : 'tenant',
        appIdProvider: () => emptyOrigin ? null : app,
        bearerTokenProvider: () => key,
      ),
      client: MockClient((http.Request r) async {
        final body = jsonDecode(r.body) as Body;
        calls.add((path: r.url.path, data: body));
        if (requiredKey != null &&
            r.headers['authorization'] != 'Bearer $requiredKey') {
          return http.Response('{"code":4011001}', 401);
        }
        return answer(r.url.path, body);
      }),
    );
  });
  tearDown(() async {
    for (final s in services) {
      s.dispose();
    }
    session.dispose();
    await ios.refresh.close();
    await ios.messages.close();
    await ios.taps.close();
    messenger.setMockMethodCallHandler(channel, null);
    await SpUtil.clear();
    await dir.delete(recursive: true);
  });
  test(
    'direct managed configuration honors original target and migration loader',
    () async {
      final root = await Directory('${dir.path}/push-kit-v1').create();
      await File('${root.path}/state.json').writeAsString(
        jsonEncode({
          'push.installation_id': 'original',
          'deferredStop:fixture': jsonEncode({
            'target': {'base': '', 'tenant': 'tenant', 'app': 'orders'},
            'user': 'a',
            'reason': 'logout',
            'at': '2025-12-01T00:00:00.000Z',
          }),
        }),
      );
      final original = backend.config.snapshot();
      app = 'other';
      session.value = const PushSession.restoring();
      answer = (_, body) => success({
        ...applied(body, 1),
        'result': 'deactivated',
        'processed': true,
      });
      final s = PushKitSupportService(
        config: PushKitSupportConfig(
          session: session,
          backendClient: backend,
          retainIngestKey: true,
          migration: PushMigration(
            originalBackend: original,
            loadBindings: (id) async => PushLegacyBindings([
              PushLegacyBinding(
                installationId: id,
                config: backend.config,
                userId: 'b',
                logoutAt: DateTime.utc(2025),
              ),
            ]),
          ),
        ),
      );
      services.add(s);
      s.start();
      await s.ready;
      expect(calls.map((c) => c.data['user_id']), unorderedEquals(['a', 'b']));
      expect(
        calls.singleWhere((c) => c.data['user_id'] == 'a').path,
        contains('/apps/orders/'),
      );
      expect(
        calls.singleWhere((c) => c.data['user_id'] == 'b').path,
        contains('/apps/other/'),
      );
      expect(s.hasPendingLogout, isFalse);
    },
  );

  PushKitSupportService create({
    bool retain = false,
    bool upgrade = false,
    PushLegacyLoader? importBindings,
    Future<PushBackendConfig?> Function(PushSession)? load,
  }) {
    final service = PushKitSupportService(
      config: PushKitSupportConfig(
        backendClient: backend,
        session: session,
        retainIngestKey: retain,
        loadBackend: load,
        migrateAuthenticatedInstallation: upgrade,
        loadLegacyBindings: importBindings,
        autoRequestPermission: false,
        onForegroundMessage: (m) {
          shown.add(m.id);
        },
        onNotificationTap: (e) {
          tapped.add(e.message.id);
        },
      ),
    );
    services.add(service);
    return service..start();
  }

  test(
    'restoring retries key removal after a confirmed offline exit',
    () async {
      final data = _LockedKeys();
      FlutterSecureStorage.setMockInitialValues(data);
      answer = (path, body) => path.endsWith('/deactivate')
          ? http.Response('', 503)
          : success(applied(body, 1));
      final first = create(retain: true);
      await first.ready;
      session.value = const PushSession.signedOut();
      await first.ready;
      expect(first.hasPendingLogout, isTrue);
      services.remove(first);
      first.dispose();
      session.value = const PushSession.restoring();
      answer = (path, body) => success({
        'installation_id': body['installation_id'],
        'processed': true,
        'result': 'deactivated',
        'binding_version': 2,
      });
      final second = create(retain: true);
      await second.ready;
      expect(second.hasPendingLogout, isFalse);
      expect(second.lastError?.code, 'push_key_storage_unavailable');
      expect(data, isNotEmpty);
      data.locked = false;
      await second.handleBackendConfigReady();
      expect(data, isEmpty);
      expect(second.lastError, isNull);
      expect(calls, hasLength(3));
    },
  );

  test(
    'old scoped account journal imports credentials and preserves unattributed entries',
    () async {
      const storage = FlutterSecureStorage();
      const slot = 'push.account.v1.installed';
      final scope = backend.config.resolveScopedUrl(
        PushBackendClient.deactivateInstallationPath,
      );
      await storage.write(
        key: slot,
        value: jsonEncode({
          scope: {
            'url': url,
            'tenant': 'tenant',
            'app': app,
            'user': 'a',
            'token': 'current',
            'previousToken': 'old',
            'credentialHistory': '["older"]',
          },
          'broken': {'user': 'alice', 'url': url},
          'pending/b': {'user': 'b'},
        }),
      );
      final result = await loadPushAccountV1('installed');
      expect(
        result.records.map((e) => e.config.resolveBearerToken()),
        unorderedEquals(['current', 'older', 'old']),
      );
      expect((await loadPushAccountV1('other')).records, isEmpty);
      await result.onImported!();
      expect(jsonDecode((await storage.read(key: slot))!), {
        'broken': {'user': 'alice', 'url': url},
        'pending/b': {'user': 'b'},
      });
      expect(
        PushBackendConfig.fromIngest({
          'base_url': url,
          'tenant_id': 'tenant',
          'app_id': app,
          'ingest_token': ' ',
          'bearer_token': key,
        })?.resolveBearerToken(),
        key,
      );
      expect(
        PushBackendConfig.fromIngest({
          'base_url': 'http://push.test',
          'tenant_id': 'tenant',
          'app_id': app,
          'ingest_token': key,
        }),
        isNull,
      );
    },
  );

  test(
    'authenticated upgrade never sends an unknown previous owner to the next login',
    () async {
      await SpUtil.putString('push.installation_id', 'installed');
      await SpUtil.putString('push.pending_deactivate_reason', 'logout');
      await SpUtil.putString('push.pending_deactivate_user_id', 'old');
      final target = backend.config.snapshot();
      url = null;
      final service = create(upgrade: true, load: (_) async => target);
      await service.ready;
      expect(service.lastError, isNull);
      expect(service.hasPendingLogout, isFalse);
      expect(calls.single.data['user_id'], 'alice');
      expect(calls.single.data['installation_id'], 'installed');
      expect(native.last.arguments['active'], isTrue);
    },
  );

  test(
    'late authenticated upgrade config may stop only the restored session',
    () async {
      await SpUtil.putString('push.installation_id', 'installed');
      await SpUtil.putString('push.last_synced_user_id', 'alice');
      final target = backend.config.snapshot();
      url = null;
      final response = Completer<PushBackendConfig>();
      final started = Completer<void>();
      final service = create(
        upgrade: true,
        retain: true,
        load: (_) {
          started.complete();
          return response.future;
        },
      );
      await started.future;
      session.value = const PushSession.signedOut();
      await service.ready;
      answer = (_, body) => success({
        ...applied(body, 3),
        'processed': true,
        'result': 'deactivated',
      });
      response.complete(target);
      await until(() => calls.isNotEmpty && !service.hasPendingLogout);
      expect(calls.single.data['user_id'], 'alice');
      expect(calls.single.data['reason'], 'logout');
    },
  );

  for (final sameUser in [false, true]) {
    test(
      'late original authenticated config after a new target login, same user=$sameUser',
      () async {
        await SpUtil.putString('push.installation_id', 'installed');
        await SpUtil.putString('push.pending_deactivate_reason', 'logout');
        await SpUtil.putString('push.pending_deactivate_user_id', 'alice');
        final old = backend.config.snapshot();
        app = 'next';
        final next = backend.config.snapshot();
        url = null;
        final response = Completer<PushBackendConfig>();
        final started = Completer<void>();
        final service = create(
          upgrade: true,
          retain: true,
          load: (_) {
            if (started.isCompleted) return Future.value(next);
            started.complete();
            return response.future;
          },
        );
        await started.future;
        session.value = const PushSession.signedOut();
        await service.ready;
        session.value = sameUser
            ? const PushSession.user('alice')
            : const PushSession.user('bob');
        await service.ready;
        expect(calls.single.path, contains('/next/'));
        answer = (path, body) => success({
          ...applied(body, 4),
          'processed': true,
          'result': 'deactivated',
        });
        response.complete(old);
        await until(
          () =>
              calls.any((e) => e.path.contains('/orders/')) &&
              !service.hasPendingLogout,
        );
        expect(calls.last.data['user_id'], 'alice');
        expect(calls.last.path, endsWith('conditional/deactivate'));
      },
    );
  }

  test(
    'retrying a locked app journal merges the exit into a signed out intent',
    () async {
      session.value = const PushSession.signedOut();
      var locked = true;
      final s = create(
        retain: true,
        importBindings: (id) async {
          if (locked) throw PlatformException(code: 'locked');
          return PushLegacyBindings([
            PushLegacyBinding(
              installationId: id,
              config: backend.config,
              userId: 'alice',
              logoutAt: DateTime.utc(2025),
            ),
          ]);
        },
      );
      await s.ready;
      expect(s.hasPendingLogout, isTrue);
      locked = false;
      answer = (_, body) => success({
        ...applied(body, 5),
        'processed': true,
        'result': 'deactivated',
      });
      await s.syncRegistration();
      expect(calls.single.data['user_id'], 'alice');
      expect(s.hasPendingLogout, isFalse);
    },
  );
  test(
    'an unreadable app journal blocks presentation until it is accessible',
    () async {
      var locked = true;
      final s = create(
        retain: true,
        importBindings: (id) async {
          if (locked) throw PlatformException(code: 'locked');
          return const PushLegacyBindings([]);
        },
      );
      await s.ready;
      expect(native.last.arguments['active'], isFalse);
      ios.messages.add(
        const PushMessage(
          id: 'old',
          wasForeground: true,
          data: {'recipient_user_id': 'alice'},
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(shown, isEmpty);
      locked = false;
      await s.syncRegistration();
      expect(native.last.arguments['active'], isTrue);
    },
  );
  test(
    'direct switch before either config is available can retire the original authenticated login',
    () async {
      await SpUtil.putString('push.installation_id', 'installed');
      await SpUtil.putString('push.last_synced_user_id', 'alice');
      final original = backend.config.snapshot();
      url = null;
      final started = Completer<void>();
      final pending = Completer<PushBackendConfig>();
      final s = create(
        retain: true,
        upgrade: true,
        load: (state) async {
          if (state.userId != 'alice') return null;
          started.complete();
          return pending.future;
        },
      );
      await started.future;
      session.value = const PushSession.user('bob');
      await s.ready;
      answer = (_, body) => success({
        ...applied(body, 5),
        'processed': true,
        'result': 'deactivated',
      });
      pending.complete(original);
      await until(() => calls.isNotEmpty && !s.isSyncing);
      expect(calls.single.data['user_id'], 'alice');
      expect(calls.single.data['reason'], 'logout');
    },
  );

  test(
    'restoring waits for a decision and keeps the late original key for logout',
    () async {
      await SpUtil.putString('push.installation_id', 'installed');
      await SpUtil.putString('push.last_synced_user_id', 'alice');
      final original = backend.config.snapshot();
      url = null;
      final started = Completer<void>();
      final pending = Completer<PushBackendConfig>();
      final s = create(
        retain: true,
        upgrade: true,
        load: (state) async {
          started.complete();
          return pending.future;
        },
      );
      final loading = s.ready;
      await started.future;
      session.value = const PushSession.restoring();
      await s.ready;
      pending.complete(original);
      await loading;
      expect(calls, isEmpty);
      answer = (_, body) => success({
        ...applied(body, 5),
        'processed': true,
        'result': 'deactivated',
      });
      session.value = const PushSession.signedOut();
      await s.ready;
      expect(calls.single.data['user_id'], 'alice');
      expect(calls.single.data['reason'], 'logout');
    },
  );

  test(
    'an expired lookup cannot release another outstanding legacy request',
    () async {
      await SpUtil.putString('push.installation_id', 'installed');
      await SpUtil.putString('push.last_synced_user_id', 'alice');
      final original = backend.config.snapshot();
      app = 'other';
      final other = backend.config.snapshot();
      url = null;
      final first = Completer<PushBackendConfig?>();
      final second = Completer<PushBackendConfig?>();
      var loads = 0;
      final s = create(
        retain: true,
        upgrade: true,
        load: (state) async {
          if (state.userId != 'alice') return other;
          return ++loads == 1 ? first.future : second.future;
        },
      );
      await s.ready;
      final loading = s.syncRegistration();
      await until(() => loads == 2);
      session.value = const PushSession.user('bob');
      await s.ready;
      first.complete(null);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      answer = (_, body) => success({
        ...applied(body, 5),
        'processed': true,
        'result': 'deactivated',
      });
      second.complete(original);
      await loading;
      expect(calls.last.data['user_id'], 'alice');
      expect(
        calls.last.path,
        endsWith('orders/installations/conditional/deactivate'),
      );
    },
  );

  test(
    'keep a second matching key while restoring the business login',
    () async {
      await SpUtil.putString('push.installation_id', 'installed');
      await SpUtil.putString('push.last_synced_user_id', 'alice');
      final expired = backend.config.snapshot();
      key = 'rotated';
      final replacement = backend.config.snapshot();
      url = null;
      final first = Completer<PushBackendConfig?>();
      final second = Completer<PushBackendConfig?>();
      var loads = 0;
      final s = create(
        retain: true,
        upgrade: true,
        load: (_) => ++loads == 1 ? first.future : second.future,
      );
      await s.ready;
      final loading = s.syncRegistration();
      await until(() => loads == 2);
      session.value = const PushSession.restoring();
      await s.ready;
      first.complete(expired);
      for (
        var i = 0;
        i < 100 && (await const FlutterSecureStorage().readAll()).isEmpty;
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(await const FlutterSecureStorage().readAll(), isNotEmpty);
      second.complete(replacement);
      await loading;
      expect(calls, isEmpty);
      requiredKey = 'rotated';
      answer = (_, body) => success({
        ...applied(body, 5),
        'processed': true,
        'result': 'deactivated',
      });
      session.value = const PushSession.signedOut();
      await s.ready;
      expect(calls.single.data['user_id'], 'alice');
      expect(s.hasPendingLogout, isFalse);
    },
  );

  test('cleanup failure cannot block migration of the old logout', () async {
    await SpUtil.putString('push.installation_id', 'installed');
    session.value = const PushSession.signedOut();
    final target = backend.config.snapshot();
    emptyOrigin = true;
    url = null;
    answer = (_, body) => success({
      ...applied(body, 5),
      'processed': true,
      'result': 'deactivated',
    });
    final s = create(
      retain: true,
      importBindings: (id) async => PushLegacyBindings([
        PushLegacyBinding(installationId: id, config: target, userId: 'alice'),
      ], onImported: () async => throw PlatformException(code: 'locked')),
    );
    await s.ready;
    expect(calls.single.data['user_id'], 'alice');
    expect(s.hasPendingLogout, isFalse);
  });

  test(
    'imported app exits use only the original installation and survive a restart',
    () async {
      await SpUtil.putString('push.installation_id', 'installed');
      session.value = const PushSession.signedOut();
      final target = backend.config.snapshot();
      emptyOrigin = true;
      url = null;
      final time = DateTime.utc(2025, 1, 1);
      final retired = <String>[];
      Future<PushLegacyBindings> load(String installation) async {
        expect(installation, 'installed');
        return PushLegacyBindings(
          [
            PushLegacyBinding(
              installationId: 'foreign',
              config: target,
              userId: 'other',
            ),
            PushLegacyBinding(
              installationId: installation,
              config: target,
              userId: 'alice',
              logoutAt: time,
            ),
          ],
          onImported: () async {
            retired.add(installation);
          },
        );
      }

      answer = (_, _) => throw http.ClientException('offline');
      final old = create(retain: true, importBindings: load);
      await old.ready;
      expect(retired, ['installed']);
      expect(old.hasPendingLogout, isTrue);
      expect(calls.single.data['deactivated_at'], time.toIso8601String());
      expect(calls.single.data['user_id'], 'alice');
      services.remove(old);
      old.dispose();
      answer = (_, body) => success({
        ...applied(body, 5),
        'processed': true,
        'result': 'deactivated',
      });
      final next = create(retain: true);
      await next.ready;
      expect(calls.last.data, calls.first.data);
      expect(next.hasPendingLogout, isFalse);
      services.remove(next);
      next.dispose();
      final again = create(retain: true, importBindings: load);
      await again.ready;
      expect(calls, hasLength(2));
    },
  );

  test(
    'legacy installation adopts the server version before account login',
    () async {
      await SpUtil.putString('push.installation_id', 'installed');
      await SpUtil.putString('push.last_synced_user_id', 'alice');
      answer = (path, data) {
        if (data['expected_binding_version'] == 0) {
          return success({
            ...applied(data, 7),
            'result': 'version_mismatch',
            'registered': false,
            'token_accepted': false,
          });
        }
        return success(applied(data, 8));
      };
      final service = create();
      await service.ready;
      expect(service.installationId, 'installed');
      expect(calls.map((c) => c.data['expected_binding_version']), [0, 7]);
      expect(calls.map((c) => c.data['operation_id']).toSet(), hasLength(2));
      for (final c in calls) {
        expect(
          c.path,
          '/v1/tenants/tenant/apps/orders/installations/conditional/upsert',
        );
        expect(c.data, containsPair('installation_id', 'installed'));
        expect(c.data, containsPair('binding_mode', 'login'));
        expect(c.data, containsPair('user_id', 'alice'));
        expect(c.data, containsPair('apns_environment', 'production'));
        expect(c.data, containsPair('push_token', 'initial'));
      }
      expect(service.lastSyncedAt, isNotNull);
    },
  );

  test(
    'lost registration response replays the exact body after a restart and key rotation',
    () async {
      answer = (path, data) {
        if (calls.length == 1) return http.Response('offline', 503);
        if (calls.length == 2) {
          return success({
            ...applied(data, 1),
            'replayed': true,
            'current_binding_version': 1,
          });
        }
        return success(applied(data, 1));
      };
      final first = create();
      await first.ready;
      expect(first.lastSyncedAt, isNull);
      first.dispose();
      services.remove(first);
      key = 'rotated-key';
      final next = create();
      await next.ready;
      expect(calls[1].data, calls.first.data);
      expect(next.lastSyncedAt, isNotNull);
      expect(
        await File('${dir.path}/push-kit-v1/state.json').readAsString(),
        isNot(contains('ingest-demo')),
      );
      await next.syncRegistration();
      expect(calls.last.path, endsWith('/conditional/upsert'));
      expect(calls.last.data['expected_binding_version'], 1);
      expect(calls.last.data.containsKey('binding_mode'), isFalse);
      expect(
        calls.last.data['operation_id'],
        isNot(calls.first.data['operation_id']),
      );
    },
  );

  test(
    'notifier switches users, signs out offline, preserves logout and stays stopped across startup',
    () async {
      var offline = true;
      answer = (path, data) {
        if (path.endsWith('deactivate')) {
          if (offline) return http.Response('missing', 404);
          return success({
            'installation_id': data['installation_id'],
            'result': 'already_deactivated',
            'binding_version': 3,
            'processed': true,
            'installation_deactivated': false,
          });
        }
        return success(applied(data, calls.length));
      };
      final first = create();
      await first.ready;
      session.value = const PushSession.user('bob');
      await first.ready;
      expect(calls.last.data['user_id'], 'bob');
      expect(calls.last.data['binding_mode'], 'login');
      expect(calls.last.data['expected_binding_version'], 1);
      session.value = const PushSession.signedOut();
      await first.ready;
      expect(calls.last.path, endsWith('/conditional/deactivate'));
      expect(calls.last.data['user_id'], 'bob');
      expect(calls.last.data['expected_binding_version'], 2);
      expect(first.installationStatus, 'deactivated');
      expect(first.lastError, isNotNull);
      first.dispose();
      services.remove(first);
      offline = false;
      final next = create();
      await next.ready;
      expect(calls[3].data, calls[2].data);
      expect(next.installationStatus, 'deactivated');
      expect(next.lastError, isNull);
      await next.handleBackendConfigReady();
      await next.syncRegistration();
      expect(calls, hasLength(4));
      session.value = const PushSession.anonymous();
      await next.ready;
      expect(calls.last.data['binding_mode'], 'anonymous');
      expect(calls.last.data.containsKey('user_id'), isFalse);
      expect(calls.last.data['user_id'], isNull);
      expect(calls.last.data['expected_binding_version'], 3);
      expect(calls.last.data['push_token'], 'initial');
      expect(next.installationStatus, 'active');
    },
  );

  test(
    'same account heartbeat uses conditional status and coalesces an uncertain result with a newer login',
    () async {
      var activeVersion = 1;
      answer = (path, data) {
        if (path.endsWith('/status')) {
          return success({
            'installation_id': data['installation_id'],
            'result': 'applied',
            'binding_version': activeVersion,
            'synced': true,
            'user_bound': true,
          });
        }
        if (calls.length == 2) return http.Response('timeout', 503);
        if (calls.length == 3) {
          activeVersion = 3;
          return success({
            ...applied(data, 2),
            'replayed': true,
            'current_binding_version': 3,
          });
        }
        if (calls.length > 3) activeVersion++;
        return success(applied(data, activeVersion));
      };
      final s = create();
      await s.ready;
      session.value = const PushSession.user('alice', loginId: 'second');
      await s.ready;
      await s.syncRegistration();
      expect(calls.last.data['expected_binding_version'], 3);
      expect(calls.last.data['binding_mode'], 'login');
      await s.refreshPlatformInfo(syncAfterRefresh: true);
      expect(calls.last.path, endsWith('/conditional/status'));
      expect(calls.last.data['expected_binding_version'], 4);
      expect(calls.last.data.containsKey('push_token'), isFalse);
      expect(s.lastError, isNull);
    },
  );

  test(
    'only the current recipient may display, route a tap, log or send a receipt',
    () async {
      final s = create();
      await s.ready;
      session.value = const PushSession.user('bob');
      await s.ready;
      PushMessage msg(String id, String? user, {String? nested}) => PushMessage(
        id: id,
        provider: 'apns',
        wasForeground: true,
        notification: PushNotification(title: id),
        data: {'recipient_user_id': ?user},
        rawPayload: {
          'message_id': id,
          'recipient_user_id': ?user,
          'data': ?nested,
        },
      );
      for (final message in [
        msg('old', 'alice'),
        msg('unknown', null),
        msg('conflict', 'bob', nested: '{"recipient_user_id":"alice"}'),
        msg('good', 'bob'),
      ]) {
        ios.messages.add(message);
        ios.taps.add(
          PushTapEvent(message: message, rawPayload: message.rawPayload),
        );
      }
      ios.taps.add(
        PushTapEvent(
          message: msg('tap-conflict', 'bob'),
          rawPayload: const {'user_id': 'alice'},
        ),
      );
      await until(
        () => calls.where((r) => r.path.contains('/events/')).length >= 2,
      );
      expect(shown, ['good']);
      expect(tapped, ['good']);
      expect(
        calls
            .where((r) => r.path.contains('/events/'))
            .map((r) => r.data['message_id']),
        ['good', 'good'],
      );
      expect(s.eventLog.join(), isNot(contains('old')));
      session.value = const PushSession.signedOut();
      ios.messages.add(msg('after', 'bob'));
      ios.taps.add(PushTapEvent(message: msg('after', 'bob')));
      await s.ready;
      expect(shown, ['good']);
      expect(tapped, ['good']);
      expect(
        native.any(
          (e) =>
              e.method == 'updatePushPresentation' &&
              e.arguments['clear'] == true &&
              e.arguments['active'] == false,
        ),
        isTrue,
      );
    },
  );

  test(
    'logout bypasses a blocked token read, even after config disappears',
    () async {
      answer = (path, data) => success(
        path.endsWith('deactivate')
            ? {
                'installation_id': data['installation_id'],
                'result': 'deactivated',
                'binding_version': 2,
                'processed': true,
              }
            : applied(data, 1),
      );
      final s = create();
      await s.ready;
      final delayed = ios.pending = Completer<PushTokenResult>();
      final active = s.syncRegistration();
      await ios.pendingStarted.future;
      url = null;
      key = null;
      session.value = const PushSession.signedOut();
      await s.ready.timeout(const Duration(seconds: 1));
      delayed.complete(ios.result('late', 'production'));
      await active;
      expect(calls, hasLength(2));
      expect(calls.last.path, endsWith('/conditional/deactivate'));
      expect(calls.last.data['user_id'], 'alice');
    },
  );
  test(
    'switch does not wait for old HTTP and an older service cannot reclaim the account',
    () async {
      final blocked = Completer<http.Response>();
      answer = (path, data) => calls.length == 2
          ? blocked.future
          : success(applied(data, calls.length));
      final a = create();
      await a.ready;
      final old = a.syncRegistration();
      await until(() => calls.length == 2);
      final oldSession = session;
      session = ValueNotifier(const PushSession.user('bob'));
      final b = create();
      await b.ready.timeout(const Duration(seconds: 1));
      blocked.complete(success(applied(calls[1].data, 1)));
      await old;
      await a.syncRegistration();
      expect(calls.map((c) => c.data['user_id']), ['alice', 'alice', 'bob']);
      oldSession.dispose();
    },
  );
  test(
    'a real status receipt needs no user_bound field and stale status recovers',
    () async {
      answer = (path, data) => success(
        path.endsWith('status')
            ? {
                'installation_id': data['installation_id'],
                'binding_version': 1,
                'result': calls.length == 3 ? 'stale' : 'applied',
                'synced': calls.length != 3,
              }
            : applied(data, calls.length),
      );
      final s = create();
      await s.ready;
      await s.refreshPlatformInfo(syncAfterRefresh: true);
      expect(s.lastError, isNull);
      await s.refreshPlatformInfo(syncAfterRefresh: true);
      expect(calls.last.data.containsKey('binding_mode'), isFalse);
      expect(calls.last.path, endsWith('/status'));
      expect(s.lastError, isNull);
    },
  );
  test(
    'logout survives process restart and missing configuration but never exposes a saved ingest key',
    () async {
      final s = create(retain: true);
      await s.ready;
      s.dispose();
      services.remove(s);
      session.value = const PushSession.signedOut();
      url = null;
      key = null;
      answer = (path, data) => success({
        'installation_id': data['installation_id'],
        'result': 'deactivated',
        'binding_version': 2,
        'processed': true,
      });
      final next = create(retain: true);
      await next.ready;
      expect(calls.last.path, endsWith('conditional/deactivate'));
      expect(calls.last.data['user_id'], 'alice');
      expect(
        await File('${dir.path}/push-kit-v1/state.json').readAsString(),
        isNot(contains('ingest-demo')),
      );
    },
  );

  test(
    'restore waits, switches with a verified cached token and never crosses APNs environments',
    () async {
      session.value = const PushSession.restoring();
      final s = create();
      await s.ready;
      expect(calls, isEmpty);
      session.value = const PushSession.user('alice');
      await s.ready;
      ios.offline = true;
      session.value = const PushSession.user('bob');
      await s.ready;
      expect(calls.last.data['user_id'], 'bob');
      expect(
        calls.last.data['token_updated_at'],
        calls.first.data['token_updated_at'],
      );
      ios.environment = 'sandbox';
      answer = (path, data) => success({
        'installation_id': data['installation_id'],
        'processed': true,
        'result': 'deactivated',
        'binding_version': 2,
      });
      session.value = const PushSession.user('charlie');
      await s.ready;
      expect(calls.last.path, endsWith('/deactivate'));
      expect(calls.last.data['user_id'], 'bob');
      expect(calls, hasLength(3));
      ios.offline = false;
      ios.tokenEnvironment = 'sandbox';
      ios.token = 'sandbox-token';
      answer = (path, data) => success(applied(data, 3));
      await s.syncRegistration();
      expect(calls.last.data['user_id'], 'charlie');
      expect(calls.last.data['binding_mode'], 'login');
      expect(calls.last.data['apns_environment'], 'sandbox');
    },
  );
  test(
    'a rejected token and invalidation cannot be reported as successful registration',
    () async {
      answer = (path, data) => success(
        path.endsWith('deactivate')
            ? {
                'installation_id': data['installation_id'],
                'processed': true,
                'result': 'token_invalid',
                'binding_version': 2,
              }
            : {...applied(data, 1), 'token_accepted': calls.length > 1},
      );
      final s = create();
      await s.ready;
      expect(s.lastSyncedAt, isNull);
      expect(s.lastError?.code, 'push_token_rejected');
      await Future<void>.delayed(const Duration(milliseconds: 2));
      await s.syncRegistration();
      expect(s.lastSyncedAt, isNotNull);
      await s.deactivateCurrentInstallation(reason: 'token_invalid');
      await s.syncRegistration();
      expect(calls, hasLength(3));
      ios.refresh.add(ios.result('replacement', 'production'));
      await until(() => calls.length == 4);
      await s.ready;
      expect(calls.last.data['push_token'], 'replacement');
      expect(s.lastError, isNull);
    },
  );
  test(
    'unconfirmed switch followed by logout also retires the previously confirmed user',
    () async {
      answer = (path, data) {
        if (calls.length == 1) return success(applied(data, 1));
        if (calls.length == 2) return http.Response('timeout', 503);
        return success({
          'installation_id': data['installation_id'],
          'processed': true,
          'result': data['user_id'] == 'alice'
              ? 'deactivated'
              : 'user_mismatch',
          'binding_version': data['user_id'] == 'alice' ? 2 : 1,
        });
      };
      final s = create();
      await s.ready;
      session.value = const PushSession.user('bob');
      await s.ready;
      session.value = const PushSession.signedOut();
      await s.ready;
      expect(calls.last.data['user_id'], 'alice');
      expect(s.hasPendingLogout, isFalse);
      expect(s.lastError, isNull);
    },
  );
  test(
    'logout races the first write, keeps 404 pending and retries once the first write returns',
    () async {
      final pending = Completer<http.Response>();
      var sent = false;
      answer = (path, data) {
        if (calls.length == 1) return pending.future;
        if (!sent) return http.Response('not found', 404);
        return success({
          'installation_id': data['installation_id'],
          'processed': true,
          'result': data['expected_binding_version'] == 0
              ? 'version_mismatch'
              : 'deactivated',
          'binding_version': data['expected_binding_version'] == 0 ? 1 : 2,
        });
      };
      final s = create();
      await until(() => calls.isNotEmpty);
      session.value = const PushSession.signedOut();
      await s.ready;
      expect(s.hasPendingLogout, isTrue);
      sent = true;
      pending.complete(success(applied(calls.first.data, 1)));
      await until(() => !s.hasPendingLogout);
      expect(calls.last.data['expected_binding_version'], 1);
      expect(calls[2].data, calls[1].data);
      expect(calls.skip(1).every((e) => e.path.endsWith('deactivate')), isTrue);
    },
  );
  test(
    'a pending registration from another APNs environment is never replayed',
    () async {
      answer = (path, data) => http.Response('unavailable', 503);
      final first = create();
      await first.ready;
      first.dispose();
      services.remove(first);
      ios.environment = ios.tokenEnvironment = 'sandbox';
      ios.token = 'sandbox';
      answer = (path, data) => success(applied(data, 2));
      final next = create();
      await next.ready;
      expect(
        calls.skip(1).every((r) => r.data['apns_environment'] == 'sandbox'),
        isTrue,
      );
      expect(
        calls.last.data['operation_id'],
        isNot(calls.first.data['operation_id']),
      );
    },
  );

  test(
    'restore keeps the binding version and routes a verified cold tap once',
    () async {
      final first = create();
      await first.ready;
      first.dispose();
      services.remove(first);
      session.value = const PushSession.restoring();
      final s = create();
      await s.ready;
      const tap = PushTapEvent(
        message: PushMessage(
          id: 'cold',
          provider: 'apns',
          data: {'recipient_user_id': 'alice'},
        ),
        launchedFromTerminated: true,
      );
      ios.taps.add(tap);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(tapped, isEmpty);
      session.value = const PushSession.user('alice');
      await s.ready;
      expect(calls[1].data.containsKey('binding_mode'), isFalse);
      await until(() => tapped.isNotEmpty);
      ios.taps.add(tap);
      await s.syncRegistration();
      expect(tapped, ['cold']);
    },
  );
  test(
    'a late backend lookup cannot send the new user to the former endpoint and a rejected key reloads once',
    () async {
      final delayed = Completer<PushBackendConfig?>();
      var requested = 0;
      answer = (path, data) => calls.length == 1
          ? http.Response('{"code":4011001}', 401)
          : success(applied(data, 1));
      final s = create(
        load: (state) async {
          requested++;
          if (state.userId == 'alice') return delayed.future;
          return PushBackendConfig(
            baseUrl: 'https://bob.test',
            tenantId: 'other',
            appId: 'bobapp',
            bearerTokenProvider: () => 'key-$requested',
          );
        },
      );
      await until(() => requested == 1);
      session.value = const PushSession.user('bob');
      await s.ready.timeout(const Duration(seconds: 1));
      delayed.complete(backend.config);
      await until(() => !s.isSyncing);
      expect(requested, 3);
      expect(calls, hasLength(2));
      expect(calls.last.data, calls.first.data);
      expect(
        calls.every(
          (r) =>
              r.path.contains('/other/apps/bobapp/') &&
              r.data['user_id'] == 'bob',
        ),
        isTrue,
      );
      expect(s.lastError, isNull);
    },
  );
  test(
    'a missing backend on account change retires the last installation before retrying configuration',
    () async {
      answer = (path, data) => success(
        path.endsWith('deactivate')
            ? {
                'installation_id': data['installation_id'],
                'processed': true,
                'result': 'deactivated',
                'binding_version': 2,
              }
            : applied(data, 1),
      );
      final s = create(
        load: (state) async => state.userId == 'alice' ? backend.config : null,
      );
      await s.ready;
      session.value = const PushSession.user('bob');
      await s.ready;
      expect(calls.last.path, endsWith('deactivate'));
      expect(calls.last.data['user_id'], 'alice');
      expect(s.lastError, isNotNull);
    },
  );

  test(
    'legacy signed-out startup retains the original owner until the backend is known',
    () async {
      await SpUtil.putString('push.installation_id', 'installed');
      await SpUtil.putString('push.last_synced_user_id', 'alice');
      session.value = const PushSession.signedOut();
      url = null;
      final s = create();
      await s.ready;
      expect(s.hasPendingLogout, isTrue);
      expect(s.lastError, isNotNull);
      s.dispose();
      services.remove(s);
      url = 'https://push.test';
      answer = (path, data) => success({
        'installation_id': data['installation_id'],
        'processed': true,
        'result': calls.length == 1 ? 'version_mismatch' : 'deactivated',
        'binding_version': calls.length,
      });
      final next = create();
      await next.ready;
      expect(next.hasPendingLogout, isFalse);
      expect(calls.last.data['user_id'], 'alice');
      expect(calls.last.data['installation_id'], 'installed');
    },
  );
  test(
    'multiple lost login replies keep every possible owner until logout is confirmed',
    () async {
      answer = (path, data) {
        if (calls.length == 1) return success(applied(data, 1));
        if (!path.endsWith('deactivate')) return http.Response('timeout', 503);
        final matches = data['user_id'] == 'bob';
        return success({
          'installation_id': data['installation_id'],
          'processed': true,
          'result': data['expected_binding_version'] == 1
              ? 'version_mismatch'
              : matches
              ? 'deactivated'
              : 'user_mismatch',
          'binding_version': matches ? 3 : 2,
        });
      };
      final s = create();
      await s.ready;
      session.value = const PushSession.user('bob');
      await s.ready;
      session.value = const PushSession.user('charlie');
      await s.ready;
      session.value = const PushSession.signedOut();
      await s.ready;
      expect(calls.last.data['user_id'], 'bob');
      expect(s.hasPendingLogout, isFalse);
      expect(calls.skip(3).every((e) => e.data['user_id'] != null), isTrue);
    },
  );
  test(
    'a deferred switch can register once the pending stop succeeds and a token arrives',
    () async {
      answer = (path, body) {
        if (!path.endsWith('deactivate')) {
          return success(applied(body, calls.length));
        }
        if (calls.length == 2) return http.Response('offline', 503);
        return success({
          'installation_id': body['installation_id'],
          'processed': true,
          'result': 'deactivated',
          'binding_version': 2,
        });
      };
      final s = create();
      await s.ready;
      ios.environment = 'sandbox';
      ios.offline = true;
      session.value = const PushSession.user('bob');
      await s.ready;
      expect(s.hasPendingLogout, isTrue);
      ios.tokenEnvironment = 'sandbox';
      ios.token = 'new';
      ios.offline = false;
      await s.syncRegistration();
      expect(calls.last.data['user_id'], 'bob');
      expect(calls.last.data['push_token'], 'new');
      expect(s.hasPendingLogout, isFalse);
    },
  );
  test(
    'a superseded logout cannot claim a newer engine even after a version conflict',
    () async {
      final gate = Completer<http.Response>();
      answer = (path, body) => path.endsWith('deactivate')
          ? gate.future
          : success(applied(body, calls.length));
      final s = create();
      await s.ready;
      session.value = const PushSession.signedOut();
      final old = s.ready;
      await until(() => calls.length == 2);
      final oldSession = session;
      session = ValueNotifier(const PushSession.user('bob'));
      final b = create();
      await b.ready;
      gate.complete(
        success({
          'installation_id': s.installationId,
          'processed': true,
          'result': 'version_mismatch',
          'binding_version': 3,
        }),
      );
      await old;
      await s.syncRegistration();
      oldSession.dispose();
      expect(calls, hasLength(3));
      expect(calls.last.data['user_id'], 'bob');
      expect(b.hasPendingLogout, isFalse);
    },
  );

  test(
    'business fields and nested recipient fields cannot authorize a managed delivery',
    () async {
      for (final provider in ['apns', 'fcm']) {
        for (final data in [
          {'user_id': 'alice'},
          {'target_user_id': 'alice'},
          {'data': '{"recipient_user_id":"alice"}'},
        ]) {
          expect(
            PushRecipient.matches(
              PushMessage(provider: provider, data: data, rawPayload: data),
              'alice',
            ),
            isFalse,
          );
        }
      }
    },
  );
  test(
    'a slow first backend lookup cannot take over a newer service',
    () async {
      final lookup = Completer<PushBackendConfig?>();
      final started = Completer<void>();
      final a = create(
        load: (state) {
          started.complete();
          return lookup.future;
        },
      );
      await started.future;
      final old = session;
      session = ValueNotifier(const PushSession.user('bob'));
      final b = create();
      await b.ready;
      lookup.complete(backend.config);
      await a.ready;
      await a.syncRegistration();
      expect(calls.map((r) => r.data['user_id']), ['bob']);
      old.dispose();
    },
  );
  test(
    'a background tap cannot leak payload to a new tenant with the same user ID',
    () async {
      answer = (path, data) => success(
        path.endsWith('deactivate')
            ? {
                'installation_id': data['installation_id'],
                'processed': true,
                'result': 'deactivated',
                'binding_version': 2,
              }
            : applied(data, 1),
      );
      final s = create();
      await s.ready;
      app = 'different';
      await s.handleBackendConfigReady();
      ios.taps.add(
        const PushTapEvent(
          message: PushMessage(
            id: 'unknown-old-app',
            provider: 'fcm',
            data: {'recipient_user_id': 'alice'},
          ),
          rawPayload: {'private': 'old-app'},
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(calls.where((r) => r.path.endsWith('/open')), isEmpty);
      expect(tapped, isEmpty);
    },
  );
  test(
    'offline logout retains its exact request until confirmed even if the next login fails',
    () async {
      var offline = false;
      answer = (path, data) =>
          offline ? http.Response('offline', 503) : success(applied(data, 1));
      final s = create();
      await s.ready;
      offline = true;
      session.value = const PushSession.signedOut();
      await s.ready;
      final stop = calls.last;
      session.value = const PushSession.user('bob');
      await s.ready;
      expect(s.hasPendingLogout, isTrue);
      expect(calls.last.data, stop.data);
      expect(calls.last.path, stop.path);
    },
  );
  test(
    '0.9 interrupted login leaves a second possible owner and an independent pending target',
    () async {
      const first = 'https://push.test/v1/tenants/tenant/apps/orders';
      const other = 'https://push.test/v1/tenants/tenant/apps/unrelated';
      final root = await Directory('${dir.path}/push-kit-v1').create();
      await File('${root.path}/state.json').writeAsString(
        jsonEncode({
          'push.installation_id': 'phone',
          '$first#owner': jsonEncode('bob'),
          '$first#identity': jsonEncode({
            'version': 1,
            'tenant': 'tenant',
            'app': 'orders',
            'user': 'alice',
            'provider': 'apns',
            'token': 'old',
            'environment': 'production',
          }),
          '$first#push.installation_status': 'active',
          '$other#push.pending_deactivate_reason': 'logout',
          '$other#push.installation_status': 'deactivated',
        }),
      );
      session.value = const PushSession.signedOut();
      answer = (path, data) => success({
        'installation_id': data['installation_id'],
        'processed': true,
        'result': data['user_id'] == 'alice' ? 'deactivated' : 'user_mismatch',
        'binding_version': 1,
      });
      final s = create();
      await s.ready;
      expect(calls.last.data['user_id'], 'alice');
      expect(
        s.hasPendingLogout,
        isTrue,
        reason: 'other scope still lacks credentials',
      );
      expect(calls.every((r) => !r.path.contains('/unrelated/')), isTrue);
      app = 'unrelated';
      await s.handleBackendConfigReady();
      expect(calls.last.path, contains('/unrelated/'));
    },
  );

  test(
    'clearing preferences immediately after start cannot erase the previous ID or pending user',
    () async {
      await SpUtil.putString('push.installation_id', 'legacy');
      await SpUtil.putString('push.pending_deactivate_reason', 'logout');
      await SpUtil.putString('push.pending_deactivate_user_id', 'alice');
      session.value = const PushSession.signedOut();
      answer = (path, data) => success({
        'installation_id': data['installation_id'],
        'processed': true,
        'result': 'deactivated',
        'binding_version': 2,
      });
      final s = create();
      await SpUtil.clear();
      await s.ready;
      expect(s.installationId, 'legacy');
      expect(calls.last.data['user_id'], 'alice');
    },
  );
  test(
    'a failed rollback mirror cannot strand the newer private logout',
    () async {
      final s = create();
      await s.ready;
      final original = SharedPreferencesStorePlatform.instance;
      SharedPreferencesStorePlatform.instance = _FailedMirror();
      answer = (path, data) => success({
        'installation_id': data['installation_id'],
        'processed': true,
        'result': 'deactivated',
        'binding_version': 2,
      });
      try {
        session.value = const PushSession.signedOut();
        await s.ready;
      } finally {
        SharedPreferencesStorePlatform.instance = original;
      }
      await s.handleBackendConfigReady();
      expect(calls.last.path, endsWith('/deactivate'));
      expect(s.hasPendingLogout, isFalse);
      expect(s.lastError, isNull);
    },
  );

  test(
    'Keychain deletion failures are visible and retried without sending a second logout',
    () async {
      final data = _LockedKeys();
      FlutterSecureStorage.setMockInitialValues(data);
      answer = (path, body) => success(
        path.endsWith('/deactivate')
            ? {
                'installation_id': body['installation_id'],
                'processed': true,
                'result': 'deactivated',
                'binding_version': 2,
              }
            : applied(body, 1),
      );
      final s = create(retain: true);
      await s.ready;
      expect(data, isNotEmpty);
      session.value = const PushSession.signedOut();
      await s.ready;
      expect(s.lastError?.code, 'push_key_storage_unavailable');
      expect(s.hasPendingLogout, isFalse);
      data.locked = false;
      await s.handleBackendConfigReady();
      expect(s.lastError, isNull);
      expect(data, isEmpty);
      expect(calls, hasLength(2));
    },
  );
  test(
    'a pending configuration cannot override a newer sign-out without a destination',
    () async {
      final loaded = Completer<PushBackendConfig?>();
      final started = Completer<void>();
      final a = create(
        load: (state) {
          started.complete();
          return loaded.future;
        },
      );
      await started.future;
      final old = session;
      session = ValueNotifier(const PushSession.signedOut());
      final config = backend.config.snapshot();
      url = null;
      key = null;
      final b = create();
      await b.ready;
      loaded.complete(config);
      await a.ready;
      expect(calls, isEmpty);
      old.dispose();
    },
  );
  test(
    'a launch response while restoring can arrive without a terminated flag',
    () async {
      session.value = const PushSession.restoring();
      final s = create();
      await s.ready;
      ios.taps.add(
        const PushTapEvent(
          message: PushMessage(
            id: 'scene-launch',
            provider: 'apns',
            rawPayload: {'recipient_user_id': 'alice'},
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 5));
      session.value = const PushSession.user('alice');
      await s.ready;
      await until(() => tapped.isNotEmpty);
      expect(tapped, ['scene-launch']);
    },
  );

  test(
    'legacy takeover without a token rebases logout before registering the new user',
    () async {
      await SpUtil.putString('push.installation_id', 'installed');
      await SpUtil.putString('push.last_synced_user_id', 'alice');
      session.value = const PushSession.user('bob');
      ios.token = null;
      answer = (path, data) {
        if (!path.endsWith('deactivate')) return success(applied(data, 8));
        return success({
          'installation_id': data['installation_id'],
          'processed': true,
          'result': data['expected_binding_version'] == 0
              ? 'version_mismatch'
              : 'deactivated',
          'binding_version': data['expected_binding_version'] == 0 ? 6 : 7,
        });
      };
      final s = create();
      await s.ready;
      expect(calls.map((r) => r.data['expected_binding_version']), [0, 6]);
      expect(calls.every((r) => r.data['user_id'] == 'alice'), isTrue);
      expect(
        calls[0].data['operation_id'],
        isNot(calls[1].data['operation_id']),
      );
      expect(s.hasPendingLogout, isFalse);
      ios.token = 'new-token';
      await s.syncRegistration();
      expect(calls.last.data['expected_binding_version'], 7);
      expect(calls.last.data['user_id'], 'bob');
      expect(s.lastError, isNull);
    },
  );
  test(
    'a lost new login never rebases an older stop onto the new binding',
    () async {
      answer = (path, data) {
        if (calls.length == 1) return success(applied(data, 1));
        if (calls.length < 4) return http.Response('timeout', 503);
        if (path.endsWith('deactivate')) {
          return success({
            'installation_id': data['installation_id'],
            'processed': true,
            'result': 'version_mismatch',
            'binding_version': 2,
          });
        }
        return success({
          ...applied(data, 2),
          'replayed': true,
          'current_binding_version': 2,
        });
      };
      final s = create();
      await s.ready;
      session.value = const PushSession.signedOut();
      await s.ready;
      session.value = const PushSession.user('alice', loginId: 'relocated');
      await s.ready;
      expect(calls, hasLength(4));
      expect(calls.last.data, calls[1].data);
      await s.syncRegistration();
      expect(calls.last.data, calls[2].data);
      expect(s.lastError, isNull);
      expect(s.hasPendingLogout, isFalse);
    },
  );

  test(
    'dynamic configuration is usable for logout before native acquisition returns',
    () async {
      await SpUtil.putString('push.installation_id', 'upgraded');
      await SpUtil.putString('push.last_synced_user_id', 'alice');
      final config = backend.config.snapshot();
      // The historical destination is known. Only its key comes from the loader.
      key = null;
      final token = ios.pending = Completer<PushTokenResult>();
      answer = (path, data) => success({
        'installation_id': data['installation_id'],
        'processed': true,
        'result': 'deactivated',
        'binding_version': 2,
      });
      final s = create(load: (_) async => config, retain: true);
      final old = s.ready;
      await ios.pendingStarted.future.timeout(const Duration(seconds: 1));
      session.value = const PushSession.signedOut();
      await s.ready;
      token.complete(ios.result('old', 'production'));
      await old;
      expect(calls, hasLength(1));
      expect(calls.single.path, endsWith('deactivate'));
      expect(calls.single.data['user_id'], 'alice');
      expect(s.hasPendingLogout, isFalse);
    },
  );
  test(
    'in-flight account switch between two sign-out candidates retries users at the new version',
    () async {
      final login = Completer<http.Response>();
      answer = (path, body) {
        if (calls.length == 1) return success(applied(body, 1));
        if (calls.length == 2) return login.future;
        final v = body['expected_binding_version'];
        final user = body['user_id'];
        return success({
          'installation_id': body['installation_id'],
          'processed': true,
          'result': v == 1
              ? (user == 'bob' ? 'user_mismatch' : 'version_mismatch')
              : (user == 'alice' ? 'user_mismatch' : 'deactivated'),
          'binding_version': v == 1
              ? (user == 'bob' ? 1 : 2)
              : (user == 'alice' ? 2 : 3),
        });
      };
      final s = create();
      await s.ready;
      session.value = const PushSession.user('bob');
      final old = s.ready;
      await until(() => calls.length == 2);
      session.value = const PushSession.signedOut();
      await s.ready;
      login.complete(success(applied(calls[1].data, 2)));
      await old;
      await s.ready;
      expect(calls.last.data['user_id'], 'bob');
      expect(calls.last.data['expected_binding_version'], 2);
      expect(s.hasPendingLogout, isFalse);
    },
  );

  test(
    'different opaque user IDs stay distinct across account changes',
    () async {
      session.value = const PushSession.user('alice ');
      final s = create();
      await s.ready;
      expect(calls.first.data['user_id'], 'alice ');
      expect(
        PushRecipient.matches(
          const PushMessage(
            provider: 'fcm',
            data: {'recipient_user_id': 'alice'},
          ),
          'alice ',
        ),
        isFalse,
      );
    },
  );
  test(
    'signed-out upgrade retains active 0.9 destinations even when multiple targets exist',
    () async {
      const first = 'https://push.test/v1/tenants/tenant/apps/orders';
      const other = 'https://push.test/v1/tenants/tenant/apps/other';
      final root = await Directory('${dir.path}/push-kit-v1').create();
      await File('${root.path}/state.json').writeAsString(
        jsonEncode({
          'push.installation_id': 'phone',
          '$first#owner': jsonEncode('alice'),
          '$first#push.installation_status': 'active',
          '$other#push.installation_status': 'deactivated',
        }),
      );
      session.value = const PushSession.signedOut();
      url = null;
      final s = create();
      await s.ready;
      expect(s.hasPendingLogout, isTrue);
      expect(s.lastError, isNotNull);
      expect(calls, isEmpty);
      url = 'https://push.test';
      answer = (path, data) => success({
        'installation_id': data['installation_id'],
        'processed': true,
        'result': 'deactivated',
        'binding_version': 2,
      });
      await s.handleBackendConfigReady();
      expect(calls.single.data['user_id'], 'alice');
      expect(s.hasPendingLogout, isFalse);
    },
  );
  test(
    'disabling key retention still removes the previous saved credential after logout',
    () async {
      final keys = <String, String>{};
      FlutterSecureStorage.setMockInitialValues(keys);
      final s = create(retain: true);
      await s.ready;
      expect(keys, isNotEmpty);
      s.dispose();
      services.remove(s);
      session.value = const PushSession.signedOut();
      answer = (path, data) => success({
        'installation_id': data['installation_id'],
        'processed': true,
        'result': 'deactivated',
        'binding_version': 2,
      });
      final b = create();
      await b.ready;
      expect(keys, isEmpty);
    },
  );
  test(
    'same login notification cannot discard an unfinished registration',
    () async {
      session.value = PushSession.user('alice', loginId: 'same');
      answer = (path, data) => calls.length == 1
          ? http.Response('timeout', 503)
          : success(applied(data, 1));
      final s = create();
      await s.ready;
      session.value = PushSession.user('alice', loginId: 'same');
      await s.ready;
      if (calls.length == 1) await s.syncRegistration();
      expect(calls.last.data, calls.first.data);
    },
  );

  test(
    'late configuration may only complete a signed-out legacy user at the original target',
    () async {
      const scope = 'https://push.test/v1/tenants/tenant/apps/orders';
      final root = await Directory('${dir.path}/push-kit-v1').create();
      await File('${root.path}/state.json').writeAsString(
        jsonEncode({
          'push.installation_id': 'phone',
          '$scope#owner': jsonEncode('alice'),
          '$scope#push.installation_status': 'active',
        }),
      );
      final lookup = Completer<PushBackendConfig?>();
      final started = Completer<void>();
      final config = backend.config.snapshot();
      url = null;
      key = null;
      final s = create(
        load: (state) {
          started.complete();
          return lookup.future;
        },
        retain: true,
      );
      final old = s.ready;
      await started.future;
      session.value = const PushSession.signedOut();
      await s.ready;
      expect(s.hasPendingLogout, isTrue);
      answer = (path, data) => success({
        'installation_id': data['installation_id'],
        'processed': true,
        'result': 'deactivated',
        'binding_version': 2,
      });
      lookup.complete(config);
      await old;
      await s.ready;
      expect(calls.single.path, endsWith('/deactivate'));
      expect(calls.single.data['user_id'], 'alice');
      expect(s.hasPendingLogout, isFalse);
    },
  );

  test(
    'a historical fixed destination is used only to retire a 0.8 installation on changing backends',
    () async {
      await SpUtil.putString('push.installation_id', 'upgraded');
      await SpUtil.putString('push.last_synced_user_id', 'alice');
      session.value = const PushSession.user('bob');
      answer = (path, body) => success(
        path.endsWith('deactivate')
            ? {
                'installation_id': body['installation_id'],
                'processed': true,
                'result': 'deactivated',
                'binding_version': 2,
              }
            : applied(body, 1),
      );
      final s = create(
        load: (_) async => PushBackendConfig(
          baseUrl: 'https://new.test',
          tenantId: 'new',
          appId: 'orders2',
          bearerTokenProvider: () => 'new-key',
        ),
      );
      await s.ready;
      expect(
        calls
            .where((r) => r.path.contains('/tenant/apps/orders/'))
            .single
            .data['user_id'],
        'alice',
      );
      expect(
        calls
            .where((r) => r.path.contains('/new/apps/orders2/'))
            .single
            .data['user_id'],
        'bob',
      );
      expect(s.hasPendingLogout, isFalse);
    },
  );
  test(
    'explicit logout of an unversioned 0.8 installation fences a lost account-switch reply',
    () async {
      await SpUtil.putString('push.installation_id', 'installed');
      await SpUtil.putString('push.last_synced_user_id', 'alice');
      session.value = const PushSession.signedOut();
      answer = (path, body) => success({
        'installation_id': body['installation_id'],
        'processed': true,
        'result': body['expected_binding_version'] == 0
            ? 'version_mismatch'
            : body['user_id'] == 'alice'
            ? 'user_mismatch'
            : 'deactivated',
        'binding_version': body['user_id'] == null ? 8 : 7,
      });
      final s = create();
      await s.ready;
      expect(calls.map((c) => c.data['user_id']), ['alice', 'alice', null]);
      expect(calls.last.data['expected_binding_version'], 7);
      expect(s.hasPendingLogout, isFalse);
    },
  );
  test(
    'legacy multiple origins remain ambiguous after a second backend is added',
    () async {
      const scope = 'https://push.test/v1/tenants/tenant/apps/orders';
      final root = await Directory('${dir.path}/push-kit-v1').create();
      await File('${root.path}/state.json').writeAsString(
        jsonEncode({
          'push.installation_id': 'installed',
          'firstOrigin': jsonEncode([scope, 'alice']),
          'multipleOrigins': 'true',
          '$scope#owner': jsonEncode('bob'),
          '$scope#push.installation_status': 'active',
        }),
      );
      session.value = const PushSession.user('bob');
      answer = (path, body) => success(
        path.endsWith('deactivate')
            ? {
                'installation_id': body['installation_id'],
                'processed': true,
                'result': 'deactivated',
                'binding_version': 2,
              }
            : applied(body, 1),
      );
      final s = create();
      await s.ready;
      app = 'second';
      session.value = const PushSession.user('alice');
      await s.ready;
      expect(native.last.arguments['active'], isFalse);
      ios.taps.add(
        const PushTapEvent(
          message: PushMessage(
            id: 'legacy',
            provider: 'apns',
            rawPayload: {'recipient_user_id': 'alice'},
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(tapped, isEmpty);
    },
  );

  test(
    'a 0.9 deferred stop stays visible until its original base URL is restored',
    () async {
      final root = await Directory('${dir.path}/push-kit-v1').create();
      await File('${root.path}/state.json').writeAsString(
        jsonEncode({
          'push.installation_id': 'phone',
          'deferredStop:fixture': jsonEncode({
            'target': {'base': '', 'tenant': 'tenant', 'app': 'orders'},
            'user': 'alice',
            'reason': 'logout',
            'at': '2026-01-01T00:00:00.000Z',
          }),
        }),
      );
      session.value = const PushSession.signedOut();
      url = null;
      final s = create();
      await s.ready;
      expect(s.hasPendingLogout, isTrue);
      expect(s.lastError?.code, 'push_target_unresolved');
      url = 'https://push.test';
      answer = (path, data) => success({
        'installation_id': data['installation_id'],
        'processed': true,
        'result': 'deactivated',
        'binding_version': 2,
      });
      await s.handleBackendConfigReady();
      expect(calls.single.data['user_id'], 'alice');
      expect(s.hasPendingLogout, isFalse);
    },
  );

  test(
    'a never-sent initial registration does not create a permanent 404 logout',
    () async {
      ios.token = null;
      answer = (path, data) => http.Response('not found', 404);
      final s = create(retain: true);
      await s.ready;
      expect(calls, isEmpty);
      session.value = const PushSession.signedOut();
      await s.ready;
      expect(calls, isEmpty);
      expect(s.hasPendingLogout, isFalse);
      expect(s.lastError, isNull);
    },
  );

  test(
    'legacy installation without a local user is fenced while waiting for an environment-matched token',
    () async {
      await SpUtil.putString('push.installation_id', 'installed');
      await SpUtil.putString('push.installation_status', 'active');
      ios.token = null;
      session.value = const PushSession.user('bob');
      answer = (path, body) {
        if (!path.endsWith('deactivate')) return success(applied(body, 3));
        return success({
          'installation_id': 'installed',
          'processed': true,
          'result': body['expected_binding_version'] == 0
              ? 'version_mismatch'
              : body['user_id'] == null
              ? 'deactivated'
              : 'user_mismatch',
          'binding_version': body['expected_binding_version'] == 0 ? 1 : 2,
        });
      };
      final s = create();
      await s.ready;
      expect(calls.map((r) => r.data['expected_binding_version']), [0, 1]);
      expect(calls.last.data['user_id'], isNull);
      expect(s.hasPendingLogout, isFalse);
      session.value = const PushSession.signedOut();
      await s.ready;
      expect(s.hasPendingLogout, isFalse);
      expect(calls, hasLength(2));
    },
  );
  test(
    'legacy ownership evidence survives active startup before an explicit logout',
    () async {
      await SpUtil.putString('push.installation_id', 'installed');
      await SpUtil.putString('push.last_synced_user_id', 'alice');
      ios.token = null;
      answer = (path, body) => success({
        'installation_id': 'installed',
        'processed': true,
        'result': body['expected_binding_version'] == 0
            ? 'version_mismatch'
            : body['user_id'] == null
            ? 'deactivated'
            : 'user_mismatch',
        'binding_version': body['user_id'] == null ? 7 : 6,
      });
      final s = create();
      await s.ready;
      expect(calls.last.data['user_id'], isNull);
      session.value = const PushSession.signedOut();
      await s.ready;
      expect(calls.last.data['user_id'], isNull);
      expect(s.hasPendingLogout, isFalse);
    },
  );

  test(
    '0.9 had already saved the token when the first acknowledgement was lost',
    () async {
      const scope = 'https://push.test/v1/tenants/tenant/apps/orders';
      final root = await Directory('${dir.path}/push-kit-v1').create();
      await File('${root.path}/state.json').writeAsString(
        jsonEncode({
          'push.installation_id': 'installed',
          '$scope#snapshot': jsonEncode({
            'provider': 'apns',
            'token': 'token',
            'available': true,
            'supportStatus': 'supported',
            'apnsEnvironment': 'production',
          }),
          '$scope#tokenAt': '2026-01-01T00:00:00Z',
        }),
      );
      session.value = const PushSession.signedOut();
      answer = (path, data) => success({
        'installation_id': data['installation_id'],
        'processed': true,
        'result': 'deactivated',
        'binding_version': 2,
      });
      final s = create();
      await s.ready;
      expect(calls.single.path, endsWith('/deactivate'));
      expect(calls.single.data['installation_id'], 'installed');
      expect(s.hasPendingLogout, isFalse);
    },
  );

  test(
    'an old target with an unknown owner does not prove a new notification origin',
    () async {
      await SpUtil.putString('push.installation_id', 'installed');
      await SpUtil.putString('push.installation_status', 'active');
      answer = (path, body) => success(
        path.endsWith('deactivate')
            ? {
                'installation_id': body['installation_id'],
                'processed': true,
                'result': 'deactivated',
                'binding_version': 2,
              }
            : applied(body, 1),
      );
      final s = create(
        load: (_) async => PushBackendConfig(
          baseUrl: 'https://new.test',
          tenantId: 'new',
          appId: 'orders',
          bearerTokenProvider: () => 'key',
        ),
      );
      await s.ready;
      expect(native.last.arguments['active'], isFalse);
      expect(s.hasPendingLogout, isFalse);
      expect(
        calls.any(
          (r) =>
              r.path.contains('/tenant/apps/orders/') &&
              r.path.endsWith('/deactivate'),
        ),
        isTrue,
      );
    },
  );

  test(
    'token refresh after offline invalidation is consumed in the same retry',
    () async {
      answer = (path, body) {
        if (calls.length == 2) return http.Response('offline', 503);
        return success(
          path.endsWith('deactivate')
              ? {
                  'installation_id': body['installation_id'],
                  'processed': true,
                  'result': 'token_invalid',
                  'binding_version': 1,
                }
              : applied(body, 1),
        );
      };
      final s = create();
      await s.ready;
      await s.deactivateCurrentInstallation(reason: 'token_invalid');
      ios.refresh.add(ios.result('replacement', 'production'));
      await until(() => calls.length >= 3);
      await s.ready;
      expect(calls.last.data['push_token'], 'replacement');
      expect(s.lastError, isNull);
    },
  );

  test(
    'a legacy target remains ambiguous even if it was already deactivated',
    () async {
      await SpUtil.putString('push.installation_id', 'old');
      await SpUtil.putString('push.installation_status', 'deactivated');
      answer = (path, body) => success(
        path.endsWith('deactivate')
            ? {
                'installation_id': body['installation_id'],
                'processed': true,
                'result': 'already_deactivated',
                'binding_version': 3,
              }
            : applied(body, 1),
      );
      final s = create(
        load: (_) async => PushBackendConfig(
          baseUrl: 'https://new.test',
          tenantId: 'new',
          appId: 'orders',
          bearerTokenProvider: () => 'key',
        ),
      );
      await s.ready;
      expect(native.last.arguments['active'], isFalse);
      ios.taps.add(
        const PushTapEvent(
          message: PushMessage(
            id: 'old',
            provider: 'apns',
            rawPayload: {'recipient_user_id': 'alice'},
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(tapped, isEmpty);
      expect(calls.where((c) => c.path.endsWith('open')), isEmpty);
    },
  );

  for (final migrate in [true, false]) {
    test(
      'an unacknowledged legacy owner is stopped by scope during a switch, changing backend=$migrate',
      () async {
        await SpUtil.putString('push.installation_id', 'installed');
        await SpUtil.putString('push.last_synced_user_id', 'alice');
        session.value = const PushSession.user('charlie');
        if (!migrate) ios.token = null;
        answer = (path, body) {
          if (!path.endsWith('/deactivate')) return success(applied(body, 1));
          return success({
            'installation_id': body['installation_id'],
            'processed': true,
            'result': body['expected_binding_version'] == 0
                ? 'version_mismatch'
                : body['user_id'] == null
                ? 'deactivated'
                : 'user_mismatch',
            'binding_version': body['user_id'] == null ? 8 : 7,
          });
        };
        final s = create(
          load: migrate
              ? (_) async => PushBackendConfig(
                  baseUrl: 'https://new.test',
                  tenantId: 'new',
                  appId: 'new-app',
                  bearerTokenProvider: () => 'key',
                )
              : null,
        );
        await s.ready;
        final stops = calls.where((r) => r.path.endsWith('/deactivate'));
        expect(stops.map((r) => r.data['user_id']), ['alice', 'alice', null]);
        expect(stops.last.data['expected_binding_version'], 7);
        expect(
          stops.every((r) => r.path.contains('/tenant/apps/orders/')),
          isTrue,
        );
        expect(s.hasPendingLogout, isFalse);
        if (migrate) {
          expect(
            calls
                .singleWhere((r) => r.path.endsWith('/upsert'))
                .data['user_id'],
            'charlie',
          );
        }
      },
    );
  }

  test(
    'anonymous session never accepts an unaddressed message after a destination change',
    () async {
      answer = (path, body) => success(
        path.endsWith('/deactivate')
            ? {
                'installation_id': body['installation_id'],
                'processed': true,
                'result': 'deactivated',
                'binding_version': 2,
              }
            : applied(body, 1),
      );
      final s = create();
      await s.ready;
      app = 'other';
      session.value = const PushSession.anonymous();
      await s.ready;
      expect(native.last.arguments['active'], isFalse);
      const msg = PushMessage(
        id: 'cross-app',
        provider: 'apns',
        wasForeground: true,
      );
      ios.messages.add(msg);
      ios.taps.add(const PushTapEvent(message: msg));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(shown, isEmpty);
      expect(tapped, isEmpty);
      expect(calls.any((r) => r.path.contains('/events/')), isFalse);
    },
  );
  for (final missing in [true, false]) {
    test(
      'a failed token_invalid on an uncertain login must not prevent recovery, missing=$missing',
      () async {
        var replacement = false;
        answer = (path, body) {
          if (path.endsWith('/deactivate')) {
            return missing
                ? http.Response('{"code":4001004}', 404)
                : success({
                    'installation_id': body['installation_id'],
                    'result': 'user_mismatch',
                    'processed': true,
                    'binding_version': 1,
                  });
          }
          if (!replacement && (missing || body['user_id'] == 'bob')) {
            return http.Response('offline', 503);
          }
          return success(applied(body, missing ? 1 : 2));
        };
        final s = create();
        await s.ready;
        if (!missing) {
          session.value = const PushSession.user('bob');
          await s.ready;
        }
        await s.deactivateCurrentInstallation(reason: 'token_invalid');
        final count = calls.length;
        replacement = true;
        ios.refresh.add(ios.result('fixed', 'production'));
        await until(() => calls.length > count);
        await s.ready;
        expect(calls.last.data['push_token'], 'fixed');
        expect(s.lastError, isNull);
      },
    );
  }

  for (final concurrent in [false, true]) {
    test(
      'a first upsert rolled back by the server leaves no phantom stop, racing=$concurrent',
      () async {
        final pending = Completer<http.Response>();
        answer = (path, data) => path.endsWith('/upsert')
            ? pending.future
            : http.Response('{"code":4001004}', 404);
        final s = create(retain: true);
        await until(() => calls.isNotEmpty);
        if (concurrent) {
          session.value = const PushSession.signedOut();
          await s.ready;
          expect(s.hasPendingLogout, isTrue);
        }
        pending.complete(
          http.Response(
            '{"code":5000002,"message":"installation update in progress, retry the same request"}',
            503,
          ),
        );
        if (!concurrent) {
          await s.ready;
          session.value = const PushSession.signedOut();
          await s.ready;
        }
        await until(() => !s.hasPendingLogout);
        expect(calls.where((r) => r.path.endsWith('/upsert')), hasLength(1));
        s.dispose();
        services.remove(s);
        final again = create(retain: true);
        await again.ready;
        expect(again.hasPendingLogout, isFalse);
      },
    );
  }

  test(
    'a rollback on retry cannot disprove an earlier unconfirmed first upsert',
    () async {
      answer = (path, data) => calls.length == 1
          ? http.Response('offline', 503)
          : path.endsWith('/upsert')
          ? http.Response('{"code":5000002}', 503)
          : http.Response('{"code":4001004}', 404);
      final s = create();
      await s.ready;
      await s.handleBackendConfigReady();
      expect(calls.last.data['operation_id'], calls.first.data['operation_id']);
      session.value = const PushSession.signedOut();
      await s.ready;
      expect(s.hasPendingLogout, isTrue);
    },
  );
  test(
    'a retry after a definite rollback still tracks an uncertain result',
    () async {
      answer = (path, data) => calls.length == 1
          ? http.Response('{"code":5000002}', 503)
          : path.endsWith('/upsert')
          ? http.Response('offline', 503)
          : http.Response('{"code":4001004}', 404);
      final s = create();
      await s.ready;
      await s.handleBackendConfigReady();
      expect(calls.last.data, calls.first.data);
      session.value = const PushSession.signedOut();
      await s.ready;
      expect(s.hasPendingLogout, isTrue);
    },
  );

  test('preserve the timestamp when adopting a 0.9 pending logout', () async {
    const scope = 'https://push.test/v1/tenants/tenant/apps/orders';
    const at = '2025-01-02T03:04:05.000Z';
    final root = await Directory('${dir.path}/push-kit-v1').create();
    await File('${root.path}/state.json').writeAsString(
      jsonEncode({
        'push.installation_id': 'installed',
        '$scope#deactivatedAt': at,
        '$scope#push.installation_status': 'deactivated',
        '$scope#push.pending_deactivate_reason': 'logout',
        '$scope#push.pending_deactivate_user_id': 'alice',
      }),
    );
    session.value = const PushSession.signedOut();
    answer = (path, data) => success({
      'installation_id': data['installation_id'],
      'processed': true,
      'result': 'deactivated',
      'binding_version': 2,
    });
    final s = create();
    await s.ready;
    expect(calls.single.data['deactivated_at'], at);
    expect(s.hasPendingLogout, isFalse);
  });

  for (final legacyStop in [false, true]) {
    test(
      'other 0.9 deactivated targets with pending exits or logins are retired, pendingExit=$legacyStop',
      () async {
        const old = 'https://push.test/v1/tenants/tenant/apps/orders';
        const next = 'https://new.test/v1/tenants/new/apps/new-app';
        final root = await Directory('${dir.path}/push-kit-v1').create();
        await File('${root.path}/state.json').writeAsString(
          jsonEncode({
            'push.installation_id': 'installed',
            '$old#push.installation_status': 'deactivated',
            '$old#identity': jsonEncode({
              'version': 1,
              'tenant': 'tenant',
              'app': 'orders',
              'user': 'alice',
              'provider': 'apns',
              'token': 'old',
              'environment': 'production',
            }),
            if (legacyStop) ...{
              '$old#push.pending_deactivate_reason': 'logout',
              '$old#push.pending_deactivate_user_id': 'bob',
            } else
              '$old#owner': jsonEncode('bob'),
            '$next#push.installation_status': 'active',
          }),
        );
        answer = (path, body) {
          if (!path.endsWith('deactivate')) return success(applied(body, 1));
          final stop = body['user_id'] == (legacyStop ? 'alice' : 'bob');
          return success({
            'installation_id': body['installation_id'],
            'processed': true,
            'result': body['expected_binding_version'] == 0
                ? 'version_mismatch'
                : stop
                ? 'deactivated'
                : 'user_mismatch',
            'binding_version': stop && body['expected_binding_version'] != 0
                ? 3
                : 2,
          });
        };
        session.value = const PushSession.user('charlie');
        final s = create(
          load: (_) async => PushBackendConfig(
            baseUrl: 'https://new.test',
            tenantId: 'new',
            appId: 'new-app',
            bearerTokenProvider: () => 'key',
          ),
        );
        await s.ready;
        final stops = calls.where((c) => c.path.endsWith('/deactivate'));
        expect(stops.last.data['user_id'], legacyStop ? 'alice' : 'bob');
        expect(stops.last.data['expected_binding_version'], 2);
        expect(
          stops.every((c) => c.path.contains('/tenant/apps/orders/')),
          isTrue,
        );
        expect(s.hasPendingLogout, isFalse);
      },
    );
  }
  for (final uncertain in [false, true]) {
    test(
      'a switch whose upsert fails can still fence the confirmed prior owner, uncertain=$uncertain',
      () async {
        answer = (path, data) {
          if (calls.length == 2) {
            return uncertain
                ? http.Response('timeout', 503)
                : http.Response('{"code":5000002}', 503);
          }
          if (path.endsWith('deactivate')) {
            return success({
              'installation_id': data['installation_id'],
              'result': 'deactivated',
              'binding_version': 2,
              'processed': true,
            });
          }
          return success(applied(data, calls.length == 1 ? 1 : 3));
        };
        final s = create();
        await s.ready;
        session.value = const PushSession.user('bob');
        await s.ready;
        expect(calls.last.path, endsWith('/deactivate'));
        expect(calls.last.data['user_id'], 'alice');
        expect(calls.last.data['expected_binding_version'], 1);
        expect(s.hasPendingLogout, isFalse);
        await s.syncRegistration();
        expect(calls.last.data['user_id'], 'bob');
        expect(calls.last.data['expected_binding_version'], 2);
        expect(calls.last.data['binding_mode'], 'login');
        expect(s.lastError, isNull);
      },
    );
  }
  test(
    'an unconfirmed new login never upgrades a stop when its response is missing',
    () async {
      answer = (path, data) {
        if (calls.length == 2) return http.Response('timeout', 503);
        if (path.endsWith('deactivate')) {
          return success({
            'installation_id': data['installation_id'],
            'result': 'version_mismatch',
            'binding_version': 2,
            'processed': true,
          });
        }
        return success(applied(data, calls.length == 1 ? 1 : 2));
      };
      final s = create();
      await s.ready;
      session.value = const PushSession.user('bob');
      await s.ready;
      expect(
        calls
            .singleWhere((c) => c.path.endsWith('/deactivate'))
            .data['expected_binding_version'],
        1,
      );
      await s.syncRegistration();
      expect(calls.last.data, calls[1].data);
      expect(s.hasPendingLogout, isFalse);
      expect(s.lastError, isNull);
    },
  );
  test(
    'an invalid token during an unconfirmed login cannot hide the prior active account',
    () async {
      var active = 'alice';
      var online = false;
      answer = (path, data) {
        if (calls.length == 1) return success(applied(data, 1));
        if (!online) return http.Response('timeout', 503);
        final match = data['user_id'] == active;
        if (match && data['reason'] == 'logout') active = '';
        return success({
          'installation_id': data['installation_id'],
          'processed': true,
          'result': match ? 'deactivated' : 'user_mismatch',
          'binding_version': match ? 2 : 1,
        });
      };
      final s = create();
      await s.ready;
      session.value = const PushSession.user('bob');
      await s.ready;
      online = true;
      await s.deactivateCurrentInstallation(reason: 'token_invalid');
      await s.syncRegistration();
      expect(active, isEmpty);
      expect(s.hasPendingLogout, isFalse);
    },
  );

  test(
    'a refresh during a pending upsert survives a second transport failure and restart',
    () async {
      answer = (path, body) => calls.length == 2 || calls.length == 3
          ? http.Response('uncertain', 503)
          : success(applied(body, 1));
      final s = create();
      await s.ready;
      await s.syncRegistration();
      ios.refresh.add(ios.result('fresh', 'production'));
      await until(() => calls.length == 3);
      await s.ready;
      s.dispose();
      services.remove(s);
      ios.offline = true;
      final next = create();
      await next.ready;
      expect(calls[2].data, calls[1].data);
      expect(calls[3].data, calls[1].data);
      expect(calls.last.data['push_token'], 'fresh');
      expect(next.lastError, isNull);
    },
  );

  test(
    'leaving before the first request leaves no phantom logout while the rollback mirror is busy',
    () async {
      final pending = ios.pending = Completer<PushTokenResult>();
      final s = create();
      final opening = s.ready;
      await ios.pendingStarted.future.timeout(const Duration(seconds: 1));
      final original = SharedPreferencesStorePlatform.instance;
      final pause = _PausedMirror();
      SharedPreferencesStorePlatform.instance = pause;
      answer = (path, data) => http.Response('{"code":4001004}', 404);
      try {
        pending.complete(ios.result('very-first', 'production'));
        await pause.saving.future.timeout(const Duration(seconds: 1));
        session.value = const PushSession.signedOut();
        pause.proceed.complete();
        await opening;
        await s.ready;
        expect(calls.where((r) => r.path.endsWith('/upsert')), isEmpty);
        expect(s.hasPendingLogout, isFalse);
        expect(s.lastError, isNull);
      } finally {
        if (!pause.proceed.isCompleted) pause.proceed.complete();
        SharedPreferencesStorePlatform.instance = original;
      }
    },
  );

  for (final pending in [true, false]) {
    test(
      'the last authenticated owner is retired while the current config is missing, pending=$pending',
      () async {
        const scope = 'https://push.test/v1/tenants/tenant/apps/orders';
        final root = await Directory('${dir.path}/push-kit-v1').create();
        await File('${root.path}/state.json').writeAsString(
          jsonEncode({
            'push.installation_id': 'installed',
            '$scope#push.installation_status': pending
                ? 'deactivated'
                : 'active',
            '$scope#identity': jsonEncode({
              'version': 1,
              'tenant': 'tenant',
              'app': 'orders',
              'user': 'alice',
              'provider': 'apns',
              'token': 'old',
              'environment': 'production',
            }),
            if (pending) ...{
              '$scope#push.pending_deactivate_reason': 'logout',
              '$scope#push.pending_deactivate_user_id': 'bob',
            } else
              '$scope#owner': jsonEncode('bob'),
          }),
        );
        session.value = const PushSession.user('bob');
        answer = (path, data) => success({
          'installation_id': data['installation_id'],
          'processed': true,
          'result': data['user_id'] == 'alice'
              ? 'deactivated'
              : 'user_mismatch',
          'binding_version': data['user_id'] == 'alice' ? 2 : 1,
        });
        final s = create(load: (_) async => null);
        await s.ready;
        expect(calls.last.path, endsWith('deactivate'));
        expect(calls.last.data['user_id'], 'alice');
        expect(s.hasPendingLogout, isFalse);
        expect(s.lastError, isNotNull);
      },
    );
  }
  for (final deferred in [false, true]) {
    test(
      'an unresolved legacy scope cannot give its notifications to the new app, deferred=$deferred',
      () async {
        url = null;
        final root = await Directory('${dir.path}/push-kit-v1').create();
        final other = {'base': '', 'tenant': 'old', 'app': 'oldapp'};
        await File('${root.path}/state.json').writeAsString(
          jsonEncode({
            'push.installation_id': 'phone',
            if (deferred)
              'deferredStop:fixture': jsonEncode({
                'target': other,
                'user': 'alice',
                'reason': 'logout',
                'at': '2026-01-01T00:00:00.000Z',
              })
            else ...{
              'legacyTarget': jsonEncode(other),
              'legacyUser': 'alice',
              'push.installation_status': 'active',
            },
          }),
        );
        final s = create(
          load: (_) async => PushBackendConfig(
            baseUrl: 'https://new.test',
            tenantId: 'new',
            appId: 'new-app',
            bearerTokenProvider: () => 'key',
          ),
        );
        await s.ready;
        expect(native.last.arguments['active'], isFalse);
        expect(s.hasPendingLogout, isTrue);
        ios.taps.add(
          const PushTapEvent(
            message: PushMessage(
              id: 'cross',
              provider: 'apns',
              rawPayload: {'recipient_user_id': 'alice'},
            ),
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 25));
        expect(tapped, isEmpty);
        expect(calls, hasLength(1));
      },
    );
  }
  test(
    'an arbitrary dynamic URL cannot consume a pending unscoped exit with matching tenant and app',
    () async {
      url = null;
      await SpUtil.putString('push.installation_id', 'phone');
      await SpUtil.putString('push.pending_deactivate_user_id', 'alice');
      await SpUtil.putString('push.pending_deactivate_reason', 'logout');
      session.value = const PushSession.user('bob');
      final s = create(
        load: (_) async => PushBackendConfig(
          baseUrl: 'https://other.test',
          tenantId: 'tenant',
          appId: 'orders',
          bearerTokenProvider: () => 'new',
        ),
      );
      await s.ready;
      expect(calls.single.data['user_id'], 'bob');
      expect(s.hasPendingLogout, isTrue);
      expect(s.lastError?.code, 'push_target_unresolved');
      expect(native.last.arguments['active'], isFalse);
      url = 'https://push.test';
      answer = (path, data) => success(
        path.endsWith('deactivate')
            ? {
                'installation_id': data['installation_id'],
                'processed': true,
                'result': 'deactivated',
                'binding_version': 2,
              }
            : applied(data, 1),
      );
      await s.handleBackendConfigReady();
      expect(
        calls.singleWhere((c) => c.path.endsWith('deactivate')).data['user_id'],
        'alice',
      );
      expect(s.hasPendingLogout, isFalse);
    },
  );
  test(
    'a valid replacement for a rejected token remains replayable while the provider is unavailable',
    () async {
      answer = (path, body) {
        if (path.endsWith('deactivate')) {
          return success({
            'installation_id': body['installation_id'],
            'processed': true,
            'result': 'token_invalid',
            'binding_version': 1,
          });
        }
        if (calls.length == 3) return http.Response('uncertain', 503);
        return success(applied(body, 1));
      };
      final s = create();
      await s.ready;
      await s.deactivateCurrentInstallation(reason: 'token_invalid');
      ios.refresh.add(ios.result('replacement', 'production'));
      await until(() => calls.length == 3);
      await s.ready;
      s.dispose();
      services.remove(s);
      ios.offline = true;
      final next = create();
      await next.ready;
      expect(calls, hasLength(4));
      expect(calls[3].data, calls[2].data);
      expect(calls.last.data['push_token'], 'replacement');
      expect(next.lastError, isNull);
    },
  );

  test(
    'a former user configuration arriving after a switch only retires the matching historical destination',
    () async {
      const scope = 'https://push.test/v1/tenants/tenant/apps/orders';
      final root = await Directory('${dir.path}/push-kit-v1').create();
      await File('${root.path}/state.json').writeAsString(
        jsonEncode({
          'push.installation_id': 'phone',
          '$scope#owner': jsonEncode('alice'),
          '$scope#push.installation_status': 'active',
        }),
      );
      final original = backend.config.snapshot();
      url = null;
      key = null;
      final lookup = Completer<PushBackendConfig?>();
      final started = Completer<void>();
      answer = (path, data) => success(
        path.endsWith('deactivate')
            ? {
                'installation_id': data['installation_id'],
                'processed': true,
                'result': 'deactivated',
                'binding_version': 2,
              }
            : applied(data, 1),
      );
      final s = create(
        load: (user) async {
          if (user.userId == 'alice') {
            started.complete();
            return lookup.future;
          }
          return PushBackendConfig(
            baseUrl: 'https://new.test',
            tenantId: 'other',
            appId: 'new',
            bearerTokenProvider: () => 'new',
          );
        },
        retain: true,
      );
      final former = s.ready;
      await started.future;
      session.value = const PushSession.user('bob');
      await s.ready;
      expect(s.hasPendingLogout, isTrue);
      expect(calls.single.data['user_id'], 'bob');
      lookup.complete(original);
      await former;
      await s.ready;
      expect(s.hasPendingLogout, isFalse);
      expect(s.lastError, isNull);
      expect(calls, hasLength(2));
      final exit = calls.singleWhere((c) => c.path.endsWith('/deactivate'));
      expect(exit.path, contains('tenant/apps/orders'));
      expect(exit.data['user_id'], 'alice');
      expect(
        calls.where(
          (c) => c.path.endsWith('upsert') && c.data['user_id'] == 'alice',
        ),
        isEmpty,
      );
      expect(s.installationStatus, 'active');
    },
  );

  test(
    'an unversioned last known account does not prove ownership while dynamic configuration is down',
    () async {
      await SpUtil.putString('push.installation_id', 'installed');
      await SpUtil.putString('push.last_synced_user_id', 'alice');
      var restored = false;
      answer = (path, body) {
        if (!path.endsWith('deactivate')) return success(applied(body, 8));
        return success({
          'installation_id': 'installed',
          'processed': true,
          'result': body['expected_binding_version'] == 0
              ? 'version_mismatch'
              : body['user_id'] == null
              ? 'deactivated'
              : 'user_mismatch',
          'binding_version': body['user_id'] == null ? 7 : 6,
        });
      };
      final s = create(load: (_) async => restored ? backend.config : null);
      await s.ready;
      expect(calls.map((r) => r.data['user_id']), ['alice', 'alice', null]);
      expect(s.hasPendingLogout, isFalse);
      expect(s.lastError?.code, 'push_config_pending');
      restored = true;
      await s.handleBackendConfigReady();
      expect(calls.last.data['binding_mode'], 'login');
      expect(calls.last.data['user_id'], 'alice');
      expect(calls.last.data['expected_binding_version'], 7);
      expect(s.lastError, isNull);
    },
  );

  for (final adopted in [false, true]) {
    for (final confirmed in [false, true]) {
      test(
        'restoring the same URL only retires an older unconfirmed binding, deferred=$adopted, confirmed=$confirmed',
        () async {
          url = null;
          if (adopted) {
            final root = await Directory('${dir.path}/push-kit-v1').create();
            await File('${root.path}/state.json').writeAsString(
              jsonEncode({
                'push.installation_id': 'phone',
                'deferredStop:fixture': jsonEncode({
                  'target': {'base': '', 'tenant': 'tenant', 'app': 'orders'},
                  'user': 'alice',
                  'reason': 'logout',
                  'at': '2026-01-01T00:00:00.000Z',
                }),
              }),
            );
          } else {
            await SpUtil.putString('push.installation_id', 'phone');
            await SpUtil.putString('push.pending_deactivate_reason', 'logout');
            await SpUtil.putString('push.pending_deactivate_user_id', 'alice');
          }
          session.value = const PushSession.user('bob');
          if (!confirmed) ios.token = null;
          final config = PushBackendConfig(
            baseUrl: 'https://push.test',
            tenantId: 'tenant',
            appId: 'orders',
            bearerTokenProvider: () => 'key',
          );
          final s = create(load: (_) async => config);
          await s.ready;
          expect(s.hasPendingLogout, isTrue);
          url = 'https://push.test';
          answer = (path, data) {
            if (!path.endsWith('/deactivate')) {
              return http.Response('{"code":5000002}', 503);
            }
            final wrong = confirmed && data['user_id'] == 'alice';
            return success({
              'installation_id': 'phone',
              'processed': true,
              'result': wrong ? 'user_mismatch' : 'deactivated',
              'binding_version': wrong ? 1 : 2,
            });
          };
          await s.handleBackendConfigReady();
          final exits = calls.where((c) => c.path.endsWith('/deactivate'));
          if (confirmed) {
            expect(exits, isEmpty);
            expect(s.installationStatus, 'active');
          } else {
            session.value = const PushSession.signedOut();
            await s.ready;
            expect(exits.single.data['user_id'], 'alice');
          }
          expect(s.hasPendingLogout, isFalse);
        },
      );
    }
  }
  test(
    'a late credential arriving while another account is loading survives a subsequent logout',
    () async {
      const scope = 'https://push.test/v1/tenants/tenant/apps/orders';
      final root = await Directory('${dir.path}/push-kit-v1').create();
      await File('${root.path}/state.json').writeAsString(
        jsonEncode({
          'push.installation_id': 'phone',
          '$scope#owner': jsonEncode('alice'),
          '$scope#push.installation_status': 'active',
        }),
      );
      final original = backend.config.snapshot();
      url = null;
      key = null;
      final a = Completer<PushBackendConfig?>(),
          b = Completer<PushBackendConfig?>();
      final loading = <String>[];
      answer = (path, data) => success({
        'installation_id': 'phone',
        'processed': true,
        'result': 'deactivated',
        'binding_version': 2,
      });
      final s = create(
        load: (user) {
          loading.add(user.userId!);
          return user.userId == 'alice' ? a.future : b.future;
        },
        retain: true,
      );
      final former = s.ready;
      await until(() => loading.isNotEmpty);
      session.value = const PushSession.user('bob');
      final switching = s.ready;
      await until(() => loading.length == 2);
      a.complete(original);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      session.value = const PushSession.signedOut();
      await s.ready;
      b.complete(null);
      await switching;
      await former;
      await s.ready;
      expect(s.hasPendingLogout, isFalse);
      expect(calls.single.data['user_id'], 'alice');
    },
  );

  test(
    'a provider rejection requests fresh APNs registration before replaying a rejected timestamp',
    () async {
      answer = (path, data) =>
          success({...applied(data, 1), 'token_accepted': calls.length > 1});
      final s = create();
      await s.ready;
      expect(s.lastError?.code, 'push_token_rejected');
      ios.offline = true;
      await s.syncRegistration();
      expect(ios.initCount, 2);
      expect(calls, hasLength(1));
      expect(s.lastSyncedAt, isNull);
      ios.refresh.add(ios.result('initial', 'production'));
      await until(() => calls.length > 1);
      await s.ready;
      expect(
        calls.last.data['token_updated_at'],
        isNot(calls.first.data['token_updated_at']),
      );
      expect(s.lastError, isNull);
      expect(s.lastSyncedAt, isNotNull);
    },
  );

  test(
    'a rejected initial login cannot erase a historical logout claimed during its flight',
    () async {
      url = null;
      final root = await Directory('${dir.path}/push-kit-v1').create();
      await File('${root.path}/state.json').writeAsString(
        jsonEncode({
          'push.installation_id': 'phone',
          'deferredStop:alice': jsonEncode({
            'target': {'base': '', 'tenant': 'tenant', 'app': 'orders'},
            'user': 'alice',
            'reason': 'logout',
            'at': '2026-01-01T00:00:00.000Z',
          }),
        }),
      );
      final b = Completer<http.Response>();
      session.value = const PushSession.user('bob');
      answer = (path, data) =>
          path.endsWith('/upsert') ? b.future : http.Response('offline', 503);
      final s = create(
        load: (_) async => PushBackendConfig(
          baseUrl: 'https://push.test',
          tenantId: 'tenant',
          appId: 'orders',
          bearerTokenProvider: () => 'key',
        ),
      );
      final attempt = s.ready;
      await until(() => calls.isNotEmpty);
      url = 'https://push.test';
      session.value = const PushSession.signedOut();
      await s.ready;
      expect(s.hasPendingLogout, isTrue);
      b.complete(http.Response('{"code":5000002}', 503));
      await attempt;
      await s.ready;
      expect(s.hasPendingLogout, isTrue);
      answer = (path, data) => success({
        'installation_id': 'phone',
        'processed': true,
        'result': 'deactivated',
        'binding_version': 2,
      });
      await s.handleBackendConfigReady();
      expect(calls.last.data['user_id'], 'alice');
      expect(s.hasPendingLogout, isFalse);
    },
  );
  test(
    'a configuration obtained after timeout still supplies its exact historical exit only',
    () async {
      const scope = 'https://push.test/v1/tenants/tenant/apps/orders';
      final root = await Directory('${dir.path}/push-kit-v1').create();
      await File('${root.path}/state.json').writeAsString(
        jsonEncode({
          'push.installation_id': 'phone',
          '$scope#owner': jsonEncode('alice'),
          '$scope#push.installation_status': 'active',
        }),
      );
      final config = backend.config.snapshot();
      url = null;
      key = null;
      final pending = Completer<PushBackendConfig?>();
      final started = Completer<void>();
      answer = (path, data) => success({
        'installation_id': 'phone',
        'processed': true,
        'result': 'deactivated',
        'binding_version': 2,
      });
      await runZoned(
        () async {
          final s = create(
            load: (_) {
              started.complete();
              return pending.future;
            },
            retain: true,
          );
          final former = s.ready;
          await started.future;
          session.value = const PushSession.signedOut();
          await s.ready;
          await former;
          expect(s.hasPendingLogout, isTrue);
          pending.complete(config);
          await until(() => !s.hasPendingLogout);
          await s.ready;
          expect(calls.single.path, endsWith('deactivate'));
          expect(calls.single.data['user_id'], 'alice');
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) =>
              parent.createTimer(
                zone,
                duration == const Duration(seconds: 10)
                    ? const Duration(milliseconds: 50)
                    : duration,
                callback,
              ),
        ),
      );
    },
  );

  test(
    'a destination change is visible while the new configuration is still missing its key',
    () async {
      var appId = 'one';
      String? ingest = 'key';
      var loads = 0;
      answer = (path, data) => success(
        path.endsWith('deactivate')
            ? {
                'installation_id': data['installation_id'],
                'processed': true,
                'result': 'deactivated',
                'binding_version': 2,
              }
            : applied(data, 1),
      );
      final s = create(
        load: (_) async {
          loads++;
          return PushBackendConfig(
            baseUrl: 'https://push.test',
            tenantId: 'tenant',
            appId: appId,
            bearerTokenProvider: () => ingest,
          );
        },
      );
      await s.ready;
      appId = 'two';
      ingest = null;
      await s.handleBackendConfigReady();
      expect(
        calls.last.path,
        endsWith('/apps/one/installations/conditional/deactivate'),
      );
      expect(s.lastError, isNotNull);
      ingest = 'next';
      await s.syncRegistration();
      expect(loads, 3);
      expect(
        calls.last.path,
        endsWith('/apps/two/installations/conditional/upsert'),
      );
      expect(s.lastError, isNull);
    },
  );

  test(
    'a retained late lookup is removed after logout even if the next app disables retention',
    () async {
      final storage = <String, String>{};
      FlutterSecureStorage.setMockInitialValues(storage);
      const scope = 'https://push.test/v1/tenants/tenant/apps/orders';
      final root = await Directory('${dir.path}/push-kit-v1').create();
      await File('${root.path}/state.json').writeAsString(
        jsonEncode({
          'push.installation_id': 'phone',
          '$scope#owner': jsonEncode('alice'),
          '$scope#push.installation_status': 'active',
        }),
      );
      final config = backend.config.snapshot();
      url = null;
      key = null;
      final lookup = Completer<PushBackendConfig?>();
      final started = Completer<void>();
      answer = (path, data) => http.Response('offline', 503);
      final s = create(
        load: (_) {
          started.complete();
          return lookup.future;
        },
        retain: true,
      );
      final former = s.ready;
      await started.future;
      session.value = const PushSession.signedOut();
      await s.ready;
      lookup.complete(config);
      await former;
      await s.ready;
      expect(storage, isNotEmpty);
      expect(s.hasPendingLogout, isTrue);
      s.dispose();
      services.remove(s);
      url = 'https://push.test';
      key = 'new';
      answer = (path, data) => success({
        'installation_id': 'phone',
        'processed': true,
        'result': 'deactivated',
        'binding_version': 2,
      });
      final next = create();
      await next.ready;
      expect(next.hasPendingLogout, isFalse);
      expect(storage, isEmpty);
    },
  );

  for (final pending in [false, true]) {
    test(
      'a login on a 0.8 rollback supersedes a previously confirmed managed logout, pending=$pending',
      () async {
        var rollback = false;
        answer = (path, data) {
          if (!path.endsWith('deactivate')) return success(applied(data, 1));
          final conflict = rollback && data['expected_binding_version'] != 3;
          return success({
            'installation_id': data['installation_id'],
            'processed': true,
            'result': conflict ? 'version_mismatch' : 'deactivated',
            'binding_version': conflict
                ? 3
                : rollback
                ? 4
                : 2,
          });
        };
        final first = create();
        await first.ready;
        session.value = const PushSession.signedOut();
        await first.ready;
        expect(await first.prepareForRollback(), isTrue);
        final id = first.installationId;
        first.dispose();
        services.remove(first);
        calls.clear();
        rollback = true;
        await SpUtil.putString('push.last_synced_user_id', 'bob');
        await SpUtil.putString('push.last_sync_action', 'upsert:login');
        await SpUtil.putString(
          'push.installation_status',
          pending ? 'deactivated' : 'active',
        );
        if (pending) {
          await SpUtil.putString('push.pending_deactivate_reason', 'logout');
          await SpUtil.putString('push.pending_deactivate_user_id', 'bob');
        }
        final returned = create();
        await returned.ready;
        expect(returned.installationId, id);
        expect(calls.last.data['user_id'], 'bob');
        expect(calls.last.data['expected_binding_version'], 3);
        expect(returned.hasPendingLogout, isFalse);
      },
    );
  }
  for (final dynamicConfig in [false, true]) {
    test(
      'same user and conflicting partial destination retire the old app, dynamic=$dynamicConfig',
      () async {
        final config = backend.config.snapshot();
        final s = create(
          load: dynamicConfig ? (_) async => backend.config : null,
        );
        await s.ready;
        app = 'other';
        url = null;
        key = null;
        answer = (path, data) => success({
          'installation_id': data['installation_id'],
          'processed': true,
          'result': 'deactivated',
          'binding_version': 2,
        });
        await s.handleBackendConfigReady();
        expect(config.appId, 'orders');
        expect(
          calls.last.path,
          endsWith('/orders/installations/conditional/deactivate'),
        );
        expect(s.hasPendingLogout, isFalse);
        expect(s.lastError, isNotNull);
      },
    );
  }
  test(
    'a queued deletion survives a new login that disables retention',
    () async {
      final storage = _LockedKeys();
      FlutterSecureStorage.setMockInitialValues(storage);
      answer = (path, data) => success(
        path.endsWith('deactivate')
            ? {
                'installation_id': data['installation_id'],
                'processed': true,
                'result': 'deactivated',
                'binding_version': 2,
              }
            : applied(data, calls.length),
      );
      final a = create(retain: true);
      await a.ready;
      session.value = const PushSession.signedOut();
      await a.ready;
      expect(a.lastError?.code, 'push_key_storage_unavailable');
      a.dispose();
      services.remove(a);
      session.value = const PushSession.user('bob');
      final b = create();
      await b.ready;
      expect(calls.last.data['user_id'], 'bob');
      expect(b.lastError?.code, 'push_key_storage_unavailable');
      storage.locked = false;
      await b.syncRegistration();
      expect(storage, isEmpty);
      expect(b.lastError, isNull);
    },
  );

  test(
    'a delayed backend still registers the current unchanged session',
    () async {
      final pending = Completer<PushBackendConfig?>();
      await runZoned(
        () async {
          final s = create(load: (_) => pending.future);
          await s.ready;
          expect(calls, isEmpty);
          pending.complete(backend.config.snapshot());
          await until(() => calls.isNotEmpty);
          await s.ready;
          expect(calls.single.data['user_id'], 'alice');
          expect(s.lastError, isNull);
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) =>
              parent.createTimer(
                zone,
                duration == const Duration(seconds: 10)
                    ? const Duration(milliseconds: 40)
                    : duration,
                callback,
              ),
        ),
      );
    },
  );
  test(
    'a confirmed rollback can still complete the original pending exit before the next registration',
    () async {
      await SpUtil.putString('push.installation_id', 'old');
      await SpUtil.putString('push.pending_deactivate_reason', 'logout');
      await SpUtil.putString('push.pending_deactivate_user_id', 'alice');
      session.value = const PushSession.user('bob');
      answer = (path, data) {
        if (path.endsWith('upsert')) {
          return http.Response('{"code":5000002}', 503);
        }
        final conflict = data['expected_binding_version'] == 0;
        return success({
          'installation_id': 'old',
          'processed': true,
          'result': conflict ? 'version_mismatch' : 'deactivated',
          'binding_version': conflict ? 3 : 4,
        });
      };
      final s = create();
      await s.ready;
      expect(calls.last.data['expected_binding_version'], 3);
      expect(calls.last.data['user_id'], 'alice');
      expect(s.hasPendingLogout, isFalse);
    },
  );
  test(
    'failure to read a retained configuration has a specific diagnostic',
    () async {
      final storage = <String, String>{};
      FlutterSecureStorage.setMockInitialValues(storage);
      final s = create(retain: true);
      await s.ready;
      s.dispose();
      services.remove(s);
      storage[storage.keys.single] = 'unreadable';
      key = null;
      session.value = const PushSession.signedOut();
      final stopped = create(retain: true);
      await stopped.ready;
      expect(stopped.hasPendingLogout, isTrue);
      expect(stopped.lastError?.code, 'push_key_storage_unavailable');
    },
  );

  for (final retryExit in [false, true]) {
    test(
      'a rollback that only wrote the 0.8 provider cache still needs confirmation after re-upgrade, priorExit=$retryExit',
      () async {
        var rollback = false;
        answer = (path, data) {
          if (!path.endsWith('deactivate')) return success(applied(data, 1));
          final conflict = rollback && data['expected_binding_version'] != 3;
          return success({
            'installation_id': data['installation_id'],
            'processed': true,
            'result': conflict ? 'version_mismatch' : 'deactivated',
            'binding_version': conflict
                ? 3
                : rollback
                ? 4
                : 2,
          });
        };
        final s = create();
        await s.ready;
        session.value = const PushSession.signedOut();
        await s.ready;
        expect(await s.prepareForRollback(), isTrue);
        final id = s.installationId;
        s.dispose();
        services.remove(s);
        calls.clear();
        rollback = true;
        if (retryExit) {
          await SpUtil.putString(
            'push.last_sync_action',
            'deactivate_retry:logout',
          );
        }
        await SpUtil.putString('push.cached_token', 'cached-without-an-ack');
        await SpUtil.putString('push.cached_token_provider', 'apns');
        await SpUtil.putString('push.cached_token_available', 'true');
        final returned = create();
        await returned.ready;
        expect(returned.installationId, id);
        expect(calls.last.data['expected_binding_version'], 3);
        expect(calls.last.data['user_id'], isNull);
        expect(calls.every((r) => r.path.endsWith('/deactivate')), isTrue);
        expect(returned.hasPendingLogout, isFalse);
      },
    );
  }

  test(
    'the original API respects a retry logout completed during a 0.8 rollback',
    () async {
      final first = create();
      await first.ready;
      expect(await first.prepareForRollback(), isTrue);
      first.dispose();
      services.remove(first);
      calls.clear();
      await SpUtil.putString('push.installation_status', 'deactivated');
      await SpUtil.putString(
        'push.last_sync_action',
        'deactivate_retry:logout',
      );
      final legacy = PushKitSupportService(
        config: PushKitSupportConfig(
          backendClient: backend,
          autoRequestPermission: false,
        ),
      );
      services.add(legacy);
      legacy.start();
      await legacy.ready;
      expect(legacy.installationStatus, 'deactivated');
      expect(calls, isEmpty);
    },
  );
  test(
    '0.9 could mark a missing installation stopped before its first registration finished',
    () async {
      const scope = 'https://push.test/v1/tenants/tenant/apps/orders';
      final root = await Directory('${dir.path}/push-kit-v1').create();
      await File('${root.path}/state.json').writeAsString(
        jsonEncode({
          'push.installation_id': 'phone',
          '$scope#push.installation_status': 'deactivated',
          '$scope#push.last_sync_action': 'deactivate:logout',
          '$scope#snapshot': jsonEncode({
            'provider': 'apns',
            'token': 'old',
            'available': true,
            'supportStatus': 'supported',
            'apnsEnvironment': 'production',
          }),
          '$scope#tokenAt': '2026-01-01T00:00:00Z',
        }),
      );
      session.value = const PushSession.signedOut();
      answer = (path, body) => http.Response('{"code":4001004}', 404);
      final s = create();
      await s.ready;
      expect(s.hasPendingLogout, isTrue);
      answer = (path, data) => success({
        'installation_id': 'phone',
        'result': data['expected_binding_version'] == 0
            ? 'version_mismatch'
            : 'deactivated',
        'processed': true,
        'binding_version': data['expected_binding_version'] == 0 ? 1 : 2,
      });
      await s.syncRegistration();
      expect(calls.last.data['expected_binding_version'], 1);
      expect(calls.every((c) => c.path.endsWith('/deactivate')), isTrue);
      expect(s.hasPendingLogout, isFalse);
    },
  );

  test(
    'a rolled back switch and failed exit preserve both exact request bodies until acceptance',
    () async {
      answer = (path, body) {
        if (calls.length == 1) return success(applied(body, 1));
        if (calls.length <= 5) return http.Response('{"code":5000002}', 503);
        return success(applied(body, 2));
      };
      final s = create();
      await s.ready;
      session.value = const PushSession.user('bob');
      await s.ready;
      await s.syncRegistration();
      expect(calls.length, 5);
      expect(calls[3].data, calls[1].data);
      expect(calls[4].data, calls[2].data);
      await s.syncRegistration();
      expect(calls.last.data, calls[1].data);
      expect(s.hasPendingLogout, isFalse);
      expect(s.lastError, isNull);
    },
  );

  for (final accepted in [true, false]) {
    test(
      'a missing configuration during an uncertain switch preserves both operations, accepted=$accepted',
      () async {
        var loaded = true;
        answer = (path, data) {
          if (calls.length == 1) return success(applied(data, 1));
          if (calls.length == 2) {
            return accepted
                ? http.Response('lost', 503)
                : http.Response('{"code":5000002}', 503);
          }
          if (calls.length == 3) return http.Response('failed', 503);
          if (path.endsWith('/deactivate')) {
            if (!accepted) return http.Response('failed', 503);
            final conflict = data['expected_binding_version'] == 1;
            return success({
              'installation_id': data['installation_id'],
              'processed': true,
              'result': conflict
                  ? 'version_mismatch'
                  : data['user_id'] == 'bob'
                  ? 'deactivated'
                  : 'user_mismatch',
              'binding_version': data['user_id'] == 'bob' ? 3 : 2,
            });
          }
          return success(applied(data, 2));
        };
        final s = create(load: (_) async => loaded ? backend.config : null);
        await s.ready;
        session.value = const PushSession.user('bob');
        await s.ready;
        expect(calls, hasLength(3));
        loaded = false;
        await s.handleBackendConfigReady();
        expect(calls, hasLength(4));
        expect(calls.last.data, calls[2].data);
        expect(s.hasPendingLogout, isTrue);
        loaded = true;
        await s.handleBackendConfigReady();
        expect(calls.last.data, calls[1].data);
        expect(s.hasPendingLogout, isFalse);
        expect(s.lastError, isNull);
        expect(s.installationStatus, 'active');
      },
    );
  }
  test(
    'ready waits for a pending prior destination when the new registration fails',
    () async {
      final pending = Completer<http.Response>();
      answer = (path, data) => path.endsWith('deactivate')
          ? pending.future
          : calls.length == 1
          ? success(applied(data, 1))
          : http.Response('failed', 503);
      final s = create();
      await s.ready;
      app = 'other';
      session.value = const PushSession.user('bob');
      var finished = false;
      final registering = s.ready.then((_) {
        finished = true;
      });
      await until(() => calls.length >= 3);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final before = finished;
      pending.complete(
        success({
          'installation_id': s.installationId,
          'processed': true,
          'result': 'deactivated',
          'binding_version': 2,
        }),
      );
      await registering;
      expect(before, isFalse);
      expect(s.hasPendingLogout, isFalse);
      expect(s.lastError, isNotNull);
    },
  );

  for (final partial in [true, false]) {
    test(
      'an in-flight login survives a reload without ${partial ? 'a key' : 'a destination'} before the first stop',
      () async {
        final b = Completer<http.Response>();
        session.value = const PushSession.anonymous();
        var available = true;
        answer = (path, data) {
          if (calls.length == 1) return success(applied(data, 1));
          if (calls.length == 2) return b.future;
          if (path.endsWith('deactivate')) {
            final conflict = data['expected_binding_version'] == 1;
            return success({
              'installation_id': data['installation_id'],
              'processed': true,
              'result': conflict ? 'version_mismatch' : 'deactivated',
              'binding_version': conflict ? 2 : 3,
            });
          }
          return success({
            ...applied(data, 2),
            'replayed': true,
            'current_binding_version': 2,
          });
        };
        final s = create(
          load: (_) async => available
              ? backend.config
              : partial
              ? PushBackendConfig(
                  baseUrl: url!,
                  tenantId: 'tenant',
                  appId: 'orders',
                )
              : null,
        );
        await s.ready;
        session.value = const PushSession.user('bob');
        final pending = s.ready;
        await until(() => calls.length == 2);
        available = false;
        await s.handleBackendConfigReady();
        b.complete(success(applied(calls[1].data, 2)));
        await pending;
        expect(calls, hasLength(3));
        expect(calls.last.data['expected_binding_version'], 1);
        expect(s.hasPendingLogout, isTrue);
        available = true;
        await s.handleBackendConfigReady();
        expect(calls.last.data, calls[1].data);
        expect(s.hasPendingLogout, isFalse);
        expect(s.lastError, isNull);
      },
    );
  }
}
