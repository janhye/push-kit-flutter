import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:push_kit/push_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sp_util/sp_util.dart';

import 'fixtures/ios_platform.dart';

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const channel = MethodChannel(PushKitChannels.method);
  late Directory dir;
  late TestIosPlatform platform;
  late ValueNotifier<PushSession> account;
  late PushBackendClient client;
  late List<({String path, Map data})> calls;
  late List<String> received;
  late List<String> opened;
  PushBinding? binding;
  const data = {
    'base_url': 'https://push.test',
    'tenant_id': 'tenant',
    'app_id': 'app',
    'ingest_token': 'ingest',
  };
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('push-bind-');
    messenger.setMockMethodCallHandler(
      channel,
      (call) async =>
          call.method == 'getPushStorageDirectory' ? dir.path : null,
    );
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    await SpUtil.getInstance();
    await SpUtil.clear();
    platform = TestIosPlatform();
    PushKitPlatform.instance = platform;
    account = ValueNotifier(const PushSession.user('a'));
    received = [];
    opened = [];
    calls = [];
    var version = 0;
    client = PushBackendClient(
      config: PushBackendConfig(baseUrl: '', tenantId: '', appId: ''),
      client: MockClient((r) async {
        final b = jsonDecode(r.body) as Map;
        final path = r.url.path;
        calls.add((path: path, data: b));
        final logout = path.endsWith('/deactivate');
        if (logout || b['binding_mode'] != null || version == 0) version++;
        return http.Response(
          jsonEncode({
            'code': 0,
            'data': {
              'installation_id': b['installation_id'],
              'result': logout ? 'deactivated' : 'applied',
              'binding_version': version,
              'registered': true,
              'token_accepted': b['push_token'] != null,
              'synced': true,
              'user_bound': b['user_id'] != null,
              'processed': true,
              'installation_deactivated': logout,
            },
          }),
          200,
        );
      }),
    );
  });
  tearDown(() async {
    binding?.dispose();
    binding = null;
    account.dispose();
    await platform.refresh.close();
    await platform.messages.close();
    await platform.taps.close();
    messenger.setMockMethodCallHandler(channel, null);
    await SpUtil.clear();
    await dir.delete(recursive: true);
  });

  test(
    'late verified identity can finish only its own legacy logout after an environment change',
    () async {
      await SpUtil.putString('push.installation_id', 'old');
      await SpUtil.putString('push.last_synced_user_id', 'a');
      account.value = const PushSession.authenticated(
        loginId: 'production-session',
      );
      var original = true;
      final started = Completer<void>();
      final config = Completer<PushContext?>();
      final push = binding = PushKit.bind(
        session: account,
        backendClient: client,
        migration: PushMigration(canAdopt: () => original),
        resolve: (_) {
          started.complete();
          return config.future;
        },
      );
      await started.future;
      original = false;
      account.value = const PushSession.signedOut();
      await push.ready;
      expect(push.hasPendingLogout, isTrue);
      config.complete(PushContext.fromIngest({...data, 'user_id': 'a'}));
      await waitFor(() => calls.isNotEmpty && !push.hasPendingLogout);
      expect(calls.single.path, endsWith('/conditional/deactivate'));
      expect(calls.single.data['user_id'], 'a');
    },
  );

  test(
    'a stale disabled refresh cannot sign out a newer confirmation',
    () async {
      final request = Completer<PushContext?>();
      var callsToResolve = 0;
      final push = binding = PushKit.bind(
        session: account,
        backendClient: client,
        resolve: (s) {
          if (++callsToResolve == 2) return request.future;
          return PushContext.fromIngest(data, userId: s.userId);
        },
      );
      await push.ready;
      final older = push.refresh();
      await waitFor(() => callsToResolve == 2);
      await push.refresh();
      expect(callsToResolve, 3);
      request.complete(const PushContext.disabled());
      await older;
      expect(calls.any((r) => r.path.endsWith('/deactivate')), isFalse);
      expect(push.lastError, isNull);
    },
  );

  test('only the verified current recipient may be registered', () async {
    final push = binding = PushKit.bind(
      session: account,
      backendClient: client,
      resolve: (_) => PushContext.fromIngest({...data, 'user_id': 'not-a'}),
    );
    await push.ready;
    expect(calls, isEmpty);
    expect(push.lastError?.code, 'push_config_pending');
    expect(
      PushContext.fromIngest({...data, 'user_id': 'not-a'}, userId: 'a'),
      isNull,
    );
  });

  test(
    'restoring an unchanged login is a pause and cannot sign the user out',
    () async {
      account.value = const PushSession.user('a', loginId: 'login-a');
      final push = binding = PushKit.bind(
        session: account,
        backendClient: client,
        resolve: (_) => PushContext.fromIngest(data, userId: 'a'),
      );
      await push.ready;
      account.value = const PushSession.restoring();
      await push.ready;
      account.value = const PushSession.authenticated(loginId: 'login-a');
      await push.ready;
      expect(calls.where((r) => r.path.endsWith('/deactivate')), isEmpty);
      expect(push.hasPendingLogout, isFalse);
      expect(push.lastError, isNull);
    },
  );

  test(
    'an unresolved switch retires the late original 0.8 owner before the next user resolves',
    () async {
      await SpUtil.putString('push.installation_id', 'installed');
      await SpUtil.putString('push.last_synced_user_id', 'a');
      account.value = const PushSession.authenticated(loginId: 'login-a');
      final started = Completer<void>();
      final config = Completer<PushContext?>();
      final push = binding = PushKit.bind(
        session: account,
        backendClient: client,
        migration: PushMigration(canAdopt: () => true),
        resolve: (s) {
          if (s.loginId != 'login-a') return null;
          started.complete();
          return config.future;
        },
      );
      final first = push.ready;
      await started.future;
      account.value = const PushSession.authenticated(loginId: 'login-b');
      await push.ready;
      config.complete(PushContext.fromIngest({...data, 'user_id': 'a'}));
      await first;
      expect(calls.single.path, endsWith('/conditional/deactivate'));
      expect(calls.single.data['user_id'], 'a');
      expect(push.hasPendingLogout, isFalse);
      expect(push.lastError?.code, 'push_identity_pending');
    },
  );

  test(
    'a temporarily unknown recipient on the same login does not unbind it',
    () async {
      account.value = const PushSession.user('a', loginId: 'login-a');
      final push = binding = PushKit.bind(
        session: account,
        backendClient: client,
        resolve: (s) => PushContext.fromIngest(data, userId: s.userId),
      );
      await push.ready;
      account.value = const PushSession.authenticated(loginId: 'login-a');
      await push.ready;
      expect(push.lastError?.code, 'push_identity_pending');
      expect(calls.where((r) => r.path.endsWith('/deactivate')), isEmpty);
      expect(push.hasPendingLogout, isFalse);
    },
  );

  for (final previousOwner in ['a', 'previous']) {
    test(
      'a verified retry unblocks a hung lookup (prior owner $previousOwner)',
      () async {
        await SpUtil.putString('push.installation_id', 'installed');
        await SpUtil.putString('push.last_synced_user_id', previousOwner);
        account.value = const PushSession.authenticated(loginId: 'login-a');
        final started = Completer<void>();
        final stale = Completer<PushContext?>();
        final push = binding = PushKit.bind(
          session: account,
          backendClient: client,
          migration: PushMigration(canAdopt: () => true),
          resolve: (s) {
            if (started.isCompleted) {
              return PushContext.fromIngest({...data, 'user_id': 'a'});
            }
            started.complete();
            return stale.future;
          },
          onForegroundMessage: (msg) {
            received.add(msg.id!);
          },
        );
        await started.future;
        await push.refresh();
        expect(push.lastError, isNull);
        expect(push.hasPendingLogout, isFalse);
        platform.messages.add(
          const PushMessage(
            provider: 'apns',
            id: 'verified',
            wasForeground: true,
            rawPayload: {'recipient_user_id': 'a'},
          ),
        );
        await waitFor(
          () =>
              received.contains('verified') &&
              calls.any((r) => r.path.endsWith('/delivered')),
        );
        stale.complete(const PushContext.disabled());
        await push.ready;
        expect(calls.where((r) => r.path.endsWith('/deactivate')), isEmpty);
      },
    );
  }
  test(
    'same user ID in a different login with no configuration retires the previous target',
    () async {
      account.value = const PushSession.user('a', loginId: 'prod');
      final push = binding = PushKit.bind(
        session: account,
        backendClient: client,
        resolve: (s) => s.loginId == 'prod'
            ? PushContext.fromIngest(data, userId: s.userId)
            : null,
      );
      await push.ready;
      account.value = const PushSession.user('a', loginId: 'test');
      await push.ready;
      expect(calls.last.path, endsWith('/deactivate'));
      expect(calls.last.data['user_id'], 'a');
      expect(push.hasPendingLogout, isFalse);
    },
  );

  test(
    'a different private recipient requires a different business login',
    () async {
      account.value = const PushSession.authenticated(loginId: 'login-a');
      var id = 'a';
      final push = binding = PushKit.bind(
        session: account,
        backendClient: client,
        resolve: (s) => PushContext.fromIngest({...data, 'user_id': id}),
      );
      await push.ready;
      id = 'b';
      await push.refresh();
      expect(calls.where((r) => r.data['user_id'] == 'b'), isEmpty);
      expect(push.lastError?.code, 'push_config_pending');
      account.value = const PushSession.authenticated(loginId: 'login-b');
      await push.ready;
      expect(calls.last.data['user_id'], 'b');
      expect(push.lastError, isNull);
    },
  );

  test(
    'equivalent authenticated snapshots do not restart identity resolution',
    () async {
      final id = ValueNotifier('same');
      account.value = PushSession.authenticated(loginId: id.value);
      var count = 0;
      final push = binding = PushKit.bind(
        session: account,
        backendClient: client,
        resolve: (_) {
          count++;
          return count == 1 ? PushContext.fromIngest(data, userId: 'a') : null;
        },
      );
      await push.ready;
      account.value = PushSession.authenticated(loginId: id.value);
      await push.ready;
      expect(count, 1);
      expect(calls.single.data['user_id'], 'a');
      expect(push.lastError, isNull);
      id.dispose();
    },
  );

  for (final next in [
    const PushSession.restoring(),
    const PushSession.authenticated(loginId: 'next'),
  ]) {
    test(
      'explicit exit survives an immediate pending session, lookup: ${next.needsIdentity}',
      () async {
        final push = binding = PushKit.bind(
          session: account,
          backendClient: client,
          resolve: (s) => PushContext.fromIngest(data, userId: s.userId),
        );
        await push.ready;
        account.value = const PushSession.signedOut();
        account.value = next;
        await push.ready;
        expect(calls.last.path, endsWith('/deactivate'));
        expect(calls.last.data['user_id'], 'a');
        expect(push.hasPendingLogout, isFalse);
      },
    );
  }

  for (final privateOwner in [false, true]) {
    test(
      'public login after signed-out upgrade requires proof and no old private user, private=$privateOwner',
      () async {
        await SpUtil.putString('push.installation_id', 'public-id');
        await SpUtil.putString('push.has_synced', 'true');
        if (privateOwner) {
          await SpUtil.putString('push.last_synced_user_id', 'a');
        }
        account.value = const PushSession.signedOut();
        final push = binding = PushKit.bind(
          session: account,
          backendClient: client,
          migration: PushMigration(canAdoptPublic: () => true),
          resolve: (_) => PushContext.fromIngest(data, allowAnonymous: true),
          onForegroundMessage: (msg) {
            received.add(msg.id!);
          },
        );
        await push.ready;
        expect(push.hasPendingLogout, isTrue);
        account.value = const PushSession.authenticated(
          loginId: 'merchant-login',
        );
        await push.ready;
        expect(push.installationId, 'public-id');
        expect(push.hasPendingLogout, privateOwner);
        expect(calls.where((r) => r.data['user_id'] == 'a'), isEmpty);
        platform.messages.add(
          const PushMessage(provider: 'fcm', id: 'public', wasForeground: true),
        );
        if (privateOwner) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
          expect(received, isEmpty);
        } else {
          await waitFor(
            () =>
                received.contains('public') &&
                calls.any((r) => r.path.endsWith('/delivered')),
          );
          expect(push.lastError, isNull);
        }
      },
    );
  }

  test(
    'after restart a restored login cannot accept a conflicting private recipient',
    () async {
      account.value = const PushSession.authenticated(loginId: 'login-a');
      var id = 'a';
      PushBinding attach() => binding = PushKit.bind(
        session: account,
        backendClient: client,
        resolve: (s) => PushContext.fromIngest({...data, 'user_id': id}),
      );
      final first = attach();
      await first.ready;
      first.dispose();
      id = 'b';
      final next = attach();
      await next.ready;
      expect(calls.where((r) => r.data['user_id'] == 'b'), isEmpty);
      expect(next.lastError, isNotNull);
      id = 'a';
      await next.refresh();
      expect(next.lastError, isNull);
    },
  );

  for (final switchLogin in [true, false]) {
    test(
      'a verified original environment supersedes a stuck query, new login=$switchLogin',
      () async {
        await SpUtil.putString('push.installation_id', 'old');
        await SpUtil.putString('push.last_synced_user_id', 'a');
        account.value = switchLogin
            ? const PushSession.authenticated(loginId: 'first')
            : const PushSession.user('a');
        final stale = Completer<PushContext?>();
        final started = Completer<void>();
        final push = binding = PushKit.bind(
          session: account,
          backendClient: client,
          migration: PushMigration(canAdopt: () => true),
          resolve: (s) {
            if (started.isCompleted) {
              return PushContext.fromIngest(
                data,
                userId: switchLogin ? 'b' : 'a',
              );
            }
            started.complete();
            return stale.future;
          },
        );
        await started.future;
        if (switchLogin) {
          account.value = const PushSession.authenticated(loginId: 'second');
        } else {
          unawaited(push.refresh());
        }
        await push.ready;
        expect(push.hasPendingLogout, isFalse);
        expect(push.lastError, isNull);
        expect(calls.last.data['user_id'], switchLogin ? 'b' : 'a');
        stale.complete(PushContext.fromIngest(data, userId: 'a'));
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(calls.where((r) => r.path.endsWith('/deactivate')), isEmpty);
      },
    );
  }

  for (final explicit in [true, false]) {
    test(
      'switch persists exit and clears delivered messages before resolving another login, explicit=$explicit',
      () async {
        final presentations = <Map>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'getPushStorageDirectory') return dir.path;
          if (call.method == 'updatePushPresentation') {
            presentations.add(call.arguments as Map);
          }
          return null;
        });
        final blocked = Completer<PushContext?>();
        final started = Completer<void>();
        final push = binding = PushKit.bind(
          session: account,
          backendClient: client,
          resolve: (s) {
            if (s.userId == 'b') {
              started.complete();
              return blocked.future;
            }
            return PushContext.fromIngest(data, userId: s.userId);
          },
        );
        await push.ready;
        presentations.clear();
        account.value = explicit
            ? const PushSession.signedOut()
            : const PushSession.restoring();
        account.value = const PushSession.user('b', loginId: 'second');
        await started.future;
        expect(presentations.any((p) => p['clear'] == true), isTrue);
        expect(
          push.hasPendingLogout || calls.last.path.endsWith('/deactivate'),
          isTrue,
        );
        blocked.complete(PushContext.fromIngest(data, userId: 'b'));
        await push.ready;
        expect(calls.last.data['user_id'], 'b');
        expect(push.hasPendingLogout, isFalse);
      },
    );
  }

  test(
    'a different environment cannot supersede the original migration evidence',
    () async {
      await SpUtil.putString('push.installation_id', 'prior-install');
      await SpUtil.putString('push.last_synced_user_id', 'a');
      account.value = const PushSession.authenticated(loginId: 'production');
      final response = Completer<PushContext?>();
      final started = Completer<void>();
      final push = binding = PushKit.bind(
        session: account,
        backendClient: client,
        migration: PushMigration(
          canAdopt: () => account.value.loginId == 'production',
        ),
        resolve: (s) {
          if (s.loginId == 'testing') {
            return PushContext.fromIngest({
              ...data,
              'app_id': 'testing',
            }, userId: 'b');
          }
          started.complete();
          return response.future;
        },
      );
      final first = push.ready;
      await started.future;
      account.value = const PushSession.authenticated(loginId: 'testing');
      await push.ready;
      expect(calls.single.path, contains('/apps/testing/'));
      expect(push.hasPendingLogout, isTrue);
      response.complete(PushContext.fromIngest(data, userId: 'a'));
      await first;
      expect(
        calls.last.path,
        endsWith('/apps/app/installations/conditional/deactivate'),
      );
      expect(calls.last.data['user_id'], 'a');
      expect(push.hasPendingLogout, isFalse);
      expect(
        calls.where(
          (r) => r.path.contains('/apps/testing/') && r.data['user_id'] == 'a',
        ),
        isEmpty,
      );
    },
  );

  for (final restart in [false, true]) {
    test(
      'a conflicting known ID cannot replace a confirmed login before or after restart ($restart)',
      () async {
        account.value = const PushSession.authenticated(loginId: 'one');
        PushBinding start() => binding = PushKit.bind(
          session: account,
          backendClient: client,
          resolve: (s) => PushContext.fromIngest(data, userId: s.userId ?? 'a'),
        );
        var push = start();
        await push.ready;
        if (restart) push.dispose();
        account.value = const PushSession.user('b', loginId: 'one');
        if (restart) push = start();
        await push.ready;
        expect(calls.map((r) => r.data['user_id']), ['a']);
        expect(push.lastError?.code, 'push_identity_conflict');
        account.value = const PushSession.user('a', loginId: 'one');
        await push.ready;
        expect(push.lastError, isNull);
        expect(calls.last.data['user_id'], 'a');
        expect(calls.where((r) => r.path.endsWith('/deactivate')), isEmpty);
      },
    );
  }
  test(
    'a late legacy owner can still exit after the new login failed to get a token',
    () async {
      await SpUtil.putString('push.installation_id', 'old');
      await SpUtil.putString('push.last_synced_user_id', 'a');
      account.value = const PushSession.authenticated(loginId: 'first');
      final stale = Completer<PushContext?>();
      final started = Completer<void>();
      platform.token = null;
      final push = binding = PushKit.bind(
        session: account,
        backendClient: client,
        migration: PushMigration(canAdopt: () => true),
        resolve: (s) {
          if (s.loginId == 'second') {
            return PushContext.fromIngest(data, userId: 'b');
          }
          started.complete();
          return stale.future;
        },
      );
      final first = push.ready;
      await started.future;
      account.value = const PushSession.authenticated(loginId: 'second');
      await push.ready;
      expect(calls, isEmpty);
      expect(push.hasPendingLogout, isTrue);
      stale.complete(PushContext.fromIngest(data, userId: 'a'));
      await first;
      expect(calls.single.path, endsWith('/deactivate'));
      expect(calls.single.data['user_id'], 'a');
      expect(push.hasPendingLogout, isFalse);
      platform.token = 'replacement';
      await push.refresh();
      expect(calls.last.data['user_id'], 'b');
      expect(push.lastError, isNull);
    },
  );

  for (final rotate in [true, false]) {
    test(
      'a public transition preserves the verified private recipient on restart, rotate=$rotate',
      () async {
        account.value = const PushSession.authenticated(loginId: 'one');
        String? id = 'a';
        var config = data;
        PushBinding attach() => binding = PushKit.bind(
          session: account,
          backendClient: client,
          resolve: (_) =>
              PushContext.fromIngest(config, userId: id, allowAnonymous: true),
        );
        final first = attach();
        await first.ready;
        id = null;
        if (rotate) config = {...data, 'base_url': 'https://rotated.test'};
        await first.refresh();
        expect(calls.any((r) => r.data['binding_mode'] == 'anonymous'), isTrue);
        first.dispose();
        id = 'b';
        final next = attach();
        await next.ready;
        expect(calls.where((r) => r.data['user_id'] == 'b'), isEmpty);
        expect(next.lastError, isNotNull);
      },
    );
  }
  test(
    'either authorized identity query can finish a logout after a refresh',
    () async {
      await SpUtil.putString('push.installation_id', 'installed');
      await SpUtil.putString('push.last_synced_user_id', 'a');
      account.value = const PushSession.authenticated(loginId: 'one');
      final requests = <Completer<PushContext?>>[];
      final push = binding = PushKit.bind(
        session: account,
        backendClient: client,
        migration: PushMigration(canAdopt: () => true),
        resolve: (_) {
          final pending = Completer<PushContext?>();
          requests.add(pending);
          return pending.future;
        },
      );
      await waitFor(() => requests.isNotEmpty);
      final load = push.refresh();
      await waitFor(() => requests.length == 2);
      account.value = const PushSession.signedOut();
      await push.ready;
      expect(push.hasPendingLogout, isTrue);
      requests.last.complete(PushContext.fromIngest(data, userId: 'a'));
      await load;
      expect(push.hasPendingLogout, isFalse);
      expect(calls.single.path, endsWith('/deactivate'));
      requests.first.complete(null);
    },
  );

  test(
    'restoring imports a verified pending exit without retiring an active journal',
    () async {
      await SpUtil.putString('push.installation_id', 'original');
      await SpUtil.putString('push.pending_deactivate_reason', 'logout');
      await SpUtil.putString('push.pending_deactivate_user_id', 'a');
      account.value = const PushSession.restoring();
      var loads = 0;
      final logout = DateTime.utc(2025, 3, 1);
      final push = binding = PushKit.bind(
        session: account,
        backendClient: client,
        resolve: (_) => throw StateError('restoring is not a new login'),
        migration: PushMigration(
          loadBindings: (id) async {
            if (++loads == 1) throw const FileSystemException();
            return PushLegacyBindings([
              PushLegacyBinding(
                installationId: id,
                config: PushBackendConfig.fromIngest(data)!,
                userId: 'a',
                logoutAt: logout,
              ),
              PushLegacyBinding(
                installationId: id,
                config: PushBackendConfig.fromIngest({
                  ...data,
                  'app_id': 'live',
                })!,
                userId: 'b',
              ),
            ]);
          },
        ),
      );
      await push.ready;
      expect(push.hasPendingLogout, isTrue);
      await push.refresh();
      expect(loads, 2);
      expect(
        calls.single.path,
        endsWith('/apps/app/installations/conditional/deactivate'),
      );
      expect(calls.single.data['user_id'], 'a');
      expect(calls.single.data['deactivated_at'], logout.toIso8601String());
    },
  );
  for (final known in [true, false]) {
    test(
      'a token event during a pending lookup belongs to the resolved login, known=$known',
      () async {
        if (!known) {
          account.value = const PushSession.authenticated(loginId: 'a');
        }
        final started = Completer<void>();
        final answer = Completer<PushContext?>();
        final push = binding = PushKit.bind(
          session: account,
          backendClient: client,
          resolve: (_) {
            started.complete();
            return answer.future;
          },
        );
        await started.future;
        platform.refresh.add(platform.result('fresh', 'production'));
        await Future<void>.delayed(Duration.zero);
        answer.complete(PushContext.fromIngest(data, userId: 'a'));
        await push.ready;
        expect(calls.single.data['push_token'], 'fresh');
      },
    );
  }
  test(
    'explicit opt-out does not reset the verified recipient of a business login',
    () async {
      account.value = const PushSession.authenticated(loginId: 'one');
      PushContext? context = PushContext.fromIngest(data, userId: 'a');
      PushBinding attach() => binding = PushKit.bind(
        session: account,
        backendClient: client,
        resolve: (_) => context,
      );
      final first = attach();
      await first.ready;
      context = const PushContext.disabled();
      await first.refresh();
      expect(calls.last.path, endsWith('/deactivate'));
      first.dispose();
      context = PushContext.fromIngest(data, userId: 'b');
      final next = attach();
      await next.ready;
      expect(calls.where((r) => r.data['user_id'] == 'b'), isEmpty);
      expect(next.lastError, isNotNull);
      context = PushContext.fromIngest(data, userId: 'a');
      await next.refresh();
      expect(calls.last.data['user_id'], 'a');
      expect(next.lastError, isNull);
    },
  );

  test(
    'a single journal from an unrelated environment cannot consume a private unscoped exit',
    () async {
      await SpUtil.putString('push.installation_id', 'installed');
      await SpUtil.putString('push.pending_deactivate_reason', 'logout');
      await SpUtil.putString('push.pending_deactivate_user_id', 'a');
      account.value = const PushSession.restoring();
      final push = binding = PushKit.bind(
        session: account,
        backendClient: client,
        resolve: (_) => null,
        migration: PushMigration(
          canAdopt: () => false,
          loadBindings: (id) async => PushLegacyBindings([
            PushLegacyBinding(
              installationId: id,
              config: PushBackendConfig.fromIngest({
                ...data,
                'app_id': 'unrelated',
              })!,
              userId: 'a',
            ),
          ]),
        ),
      );
      await push.ready;
      expect(calls, isEmpty);
      expect(push.hasPendingLogout, isTrue);
    },
  );

  test('a transport default is never evidence of the legacy target', () async {
    await SpUtil.putString('push.installation_id', 'installed');
    await SpUtil.putString('push.pending_deactivate_reason', 'logout');
    await SpUtil.putString('push.pending_deactivate_user_id', 'a');
    account.value = const PushSession.signedOut();
    final requests = <Uri>[];
    final transport = PushBackendClient(
      config: PushBackendConfig.fromIngest({...data, 'app_id': 'unrelated'})!,
      client: MockClient((request) async {
        requests.add(request.url);
        return http.Response('', 503);
      }),
    );
    var original = false;
    final push = binding = PushKit.bind(
      session: account,
      backendClient: transport,
      migration: PushMigration(canAdopt: () => original),
      resolve: (s) => PushContext.fromIngest(data, userId: s.userId),
    );
    await push.ready;
    expect(requests, isEmpty);
    expect(push.hasPendingLogout, isTrue);
    original = true;
    account.value = const PushSession.user('a', loginId: 'prod');
    await push.ready;
    expect(requests, isNotEmpty);
    expect(requests.every((uri) => uri.path.contains('/apps/app/')), isTrue);
  });

  for (final action in ['confirm', 'switch', 'logout', 'restored']) {
    test(
      'iOS scene tap with known user during initial config waits for confirmation, $action',
      () async {
        if (action == 'restored') account.value = const PushSession.restoring();
        final started = Completer<void>();
        final pending = Completer<PushContext?>();
        final push = binding = PushKit.bind(
          session: account,
          backendClient: client,
          resolve: (s) {
            if (s.userId == 'b') {
              return PushContext.fromIngest(data, userId: 'b');
            }
            started.complete();
            return pending.future;
          },
          onNotificationTap: (tap) {
            opened.add(tap.message.id!);
          },
        );
        if (action == 'restored') {
          await push.ready;
          account.value = const PushSession.user('a');
        }
        final first = push.ready;
        await started.future;
        const tap = PushTapEvent(
          message: PushMessage(
            provider: 'apns',
            id: 'scene',
            rawPayload: {'recipient_user_id': 'a'},
          ),
        );
        platform.taps.add(tap);
        platform.taps.add(tap);
        await Future<void>.delayed(Duration.zero);
        expect(opened, isEmpty);
        if (action == 'switch') account.value = const PushSession.user('b');
        if (action == 'logout') account.value = const PushSession.signedOut();
        pending.complete(PushContext.fromIngest(data, userId: 'a'));
        await first;
        if (action == 'confirm' || action == 'restored') {
          await waitFor(
            () =>
                opened.isNotEmpty && calls.any((r) => r.path.endsWith('/open')),
          );
          expect(opened, ['scene']);
        } else {
          await Future<void>.delayed(const Duration(milliseconds: 15));
          expect(opened, isEmpty);
          expect(calls.any((r) => r.path.endsWith('/open')), isFalse);
        }
      },
    );
  }

  test(
    'a successful stale lookup cannot create an exit during the same offline login',
    () async {
      await SpUtil.putString('push.installation_id', 'installed');
      await SpUtil.putString('push.last_synced_user_id', 'a');
      account.value = const PushSession.user('a', loginId: 'one');
      final original = Completer<PushContext?>();
      final started = Completer<void>();
      final push = binding = PushKit.bind(
        session: account,
        backendClient: client,
        migration: PushMigration(canAdopt: () => true),
        resolve: (_) {
          if (started.isCompleted) return null;
          started.complete();
          return original.future;
        },
      );
      final first = push.ready;
      await started.future;
      await push.refresh();
      original.complete(PushContext.fromIngest(data, userId: 'a'));
      await first;
      await push.refresh();
      expect(calls, isEmpty);
      expect(push.hasPendingLogout, isFalse);
    },
  );
  for (final public in [false, true]) {
    for (final reason in ['logout', 'token_invalid']) {
      for (final trusted in [true, false]) {
        test(
          'deferred 0.9 $reason is fenced by a confirmed original login, trusted=$trusted public=$public',
          () async {
            final root = await Directory('${dir.path}/push-kit-v1').create();
            await File('${root.path}/state.json').writeAsString(
              jsonEncode({
                'push.installation_id': 'installed',
                'deferredStop:fixture': jsonEncode({
                  'target': {'base': '', 'tenant': 'tenant', 'app': 'app'},
                  'user': public ? null : 'former',
                  'reason': reason,
                  'at': '2025-12-01T00:00:00.000Z',
                }),
              }),
            );
            if (public) account.value = const PushSession.anonymous();
            final push = binding = PushKit.bind(
              session: account,
              backendClient: client,
              migration: PushMigration(
                canAdopt: () => !public && trusted,
                canAdoptPublic: () => public && trusted,
              ),
              resolve: (s) => PushContext.fromIngest(
                data,
                userId: s.userId,
                allowAnonymous: public,
              ),
              onForegroundMessage: (m) {
                received.add(m.id!);
              },
            );
            await push.ready;
            expect(push.installationId, 'installed');
            expect(push.hasPendingLogout, !trusted && reason == 'logout');
            expect(
              push.lastError?.code,
              trusted ? null : 'push_target_unresolved',
            );
            expect(calls.single.data['user_id'], public ? null : 'a');
            if (trusted) {
              platform.messages.add(
                PushMessage(
                  provider: 'fcm',
                  id: 'ok',
                  wasForeground: true,
                  data: {if (!public) 'recipient_user_id': 'a'},
                ),
              );
              await waitFor(
                () =>
                    received.isNotEmpty &&
                    calls.any((c) => c.path.endsWith('/delivered')),
              );
            }
          },
        );
      }
    }
  }
  test(
    'a late anonymous configuration can retire only a proven anonymous binding',
    () async {
      account.value = const PushSession.anonymous();
      final first = binding = PushKit.bind(
        session: account,
        backendClient: client,
        retainIngestKey: false,
        resolve: (_) => PushContext.fromIngest(data, allowAnonymous: true),
      );
      await first.ready;
      first.dispose();
      final pending = Completer<PushContext?>();
      final started = Completer<void>();
      final next = binding = PushKit.bind(
        session: account,
        backendClient: client,
        resolve: (_) {
          started.complete();
          return pending.future;
        },
      );
      final attempt = next.ready;
      await started.future;
      account.value = const PushSession.signedOut();
      await next.ready;
      expect(next.hasPendingLogout, isTrue);
      pending.complete(PushContext.fromIngest(data, allowAnonymous: true));
      await attempt;
      expect(next.hasPendingLogout, isFalse);
      expect(calls.last.path, endsWith('/deactivate'));
      expect(calls.last.data['user_id'], isNull);
    },
  );

  for (final phase in ['restoring', 'signedOut', 'conflict', 'unresolved']) {
    test(
      'an explicitly supplied original target can retire a deferred 0.9 logout before login, phase=$phase',
      () async {
        final root = await Directory('${dir.path}/push-kit-v1').create();
        await File('${root.path}/state.json').writeAsString(
          jsonEncode({
            'push.installation_id': 'installed',
            'deferredStop:fixture': jsonEncode({
              'target': {'base': '', 'tenant': 'tenant', 'app': 'app'},
              'user': 'a',
              'reason': 'logout',
              'at': '2025-12-01T00:00:00.000Z',
            }),
          }),
        );
        if (phase == 'unresolved') {
          account.value = const PushSession.restoring();
          final paused = binding = PushKit.bind(
            session: account,
            backendClient: client,
            resolve: (_) => null,
          );
          await paused.ready;
          expect(paused.hasPendingLogout, isTrue);
          expect(paused.lastError?.code, 'push_target_unresolved');
          expect(calls, isEmpty);
          paused.dispose();
        }
        if (phase == 'conflict') {
          account.value = const PushSession.user('b', loginId: 'unchanged');
          final first = binding = PushKit.bind(
            session: account,
            backendClient: client,
            resolve: (s) => PushContext.fromIngest({
              ...data,
              'app_id': 'other',
            }, userId: s.userId),
          );
          await first.ready;
          expect(first.hasPendingLogout, isTrue);
          expect(calls.single.data['user_id'], 'b');
          first.dispose();
          calls.clear();
          account.value = const PushSession.user('c', loginId: 'unchanged');
        } else {
          account.value = phase != 'signedOut'
              ? const PushSession.restoring()
              : const PushSession.signedOut();
        }
        final push = binding = PushKit.bind(
          session: account,
          backendClient: client,
          migration: PushMigration(
            originalBackend: PushBackendConfig.fromIngest(data),
          ),
          resolve: (_) =>
              throw StateError('should not query a logged-out user'),
        );
        await push.ready;
        if (phase == 'conflict') {
          expect(push.lastError?.code, 'push_identity_conflict');
        }
        expect(push.hasPendingLogout, isFalse);
        expect(
          calls.single.path,
          endsWith('/apps/app/installations/conditional/deactivate'),
        );
        expect(calls.single.data['user_id'], 'a');
        expect(calls.single.data['deactivated_at'], '2025-12-01T00:00:00.000Z');
      },
    );
  }

  test(
    'reimport during restoration never turns a live journal into a logout',
    () async {
      var loads = 0;
      final token = platform.pending = Completer<PushTokenResult>();
      final push = binding = PushKit.bind(
        session: account,
        backendClient: client,
        resolve: (s) => PushContext.fromIngest(data, userId: s.userId),
        migration: PushMigration(
          loadBindings: (id) async {
            loads++;
            return PushLegacyBindings([
              PushLegacyBinding(
                installationId: id,
                config: PushBackendConfig.fromIngest(data)!,
                userId: 'a',
              ),
            ], onImported: () async => throw const FileSystemException());
          },
        ),
      );
      final initial = push.ready;
      await platform.pendingStarted.future;
      account.value = const PushSession.restoring();
      await push.ready;
      platform.pending = null;
      token.complete(platform.result('fresh', 'production'));
      await initial;
      expect(loads, greaterThanOrEqualTo(2));
      expect(calls, isEmpty);
      expect(push.hasPendingLogout, isFalse);
      account.value = const PushSession.signedOut();
      await push.ready;
      expect(calls.single.path, endsWith('/deactivate'));
      expect(calls.single.data['user_id'], 'a');
    },
  );

  test('public migration cannot consume a deferred personal exit', () async {
    final root = await Directory('${dir.path}/push-kit-v1').create();
    await File('${root.path}/state.json').writeAsString(
      jsonEncode({
        'push.installation_id': 'installed',
        'deferredStop:fixture': jsonEncode({
          'target': {'base': '', 'tenant': 'tenant', 'app': 'app'},
          'user': 'former',
          'reason': 'logout',
          'at': '2025-12-01T00:00:00.000Z',
        }),
      }),
    );
    account.value = const PushSession.anonymous();
    final push = binding = PushKit.bind(
      session: account,
      backendClient: client,
      migration: PushMigration(canAdoptPublic: () => true),
      resolve: (_) => PushContext.fromIngest(data, allowAnonymous: true),
    );
    await push.ready;
    expect(push.hasPendingLogout, isTrue);
    expect(push.lastError?.code, 'push_target_unresolved');
    expect(calls.single.data['user_id'], isNull);
  });

  for (final signOut in [false, true]) {
    test(
      'a slow historical target does not block other exits or identity lookup, signOut=$signOut',
      () async {
        if (signOut) {
          await SpUtil.putString('push.installation_id', 'installed');
          await SpUtil.putString('push.last_synced_user_id', 'a');
        }
        final release = Completer<void>();
        var resolving = false;
        account.value = const PushSession.authenticated(loginId: 'new-login');
        final push = binding = PushKit.bind(
          session: account,
          backendClient: PushBackendClient(
            config: client.config,
            client: MockClient((r) async {
              final body = jsonDecode(r.body) as Map;
              calls.add((path: r.url.path, data: body));
              if (calls.length == 1) await release.future;
              return http.Response(
                jsonEncode({
                  'code': 0,
                  'data': {
                    'installation_id': body['installation_id'],
                    'binding_version': 1,
                    'result': 'deactivated',
                    'processed': true,
                    'installation_deactivated': true,
                  },
                }),
                200,
              );
            }),
          ),
          resolve: (_) {
            resolving = true;
            return signOut ? PushContext.fromIngest(data, userId: 'a') : null;
          },
          migration: PushMigration(
            canAdopt: () => signOut,
            loadBindings: (id) async => PushLegacyBindings([
              for (final app in ['old1', 'old2'])
                PushLegacyBinding(
                  installationId: id,
                  userId: 'old',
                  logoutAt: DateTime.utc(2025),
                  config: PushBackendConfig.fromIngest({
                    ...data,
                    'app_id': app,
                  })!,
                ),
            ]),
          ),
        );
        final initial = push.ready;
        try {
          await waitFor(() => resolving && calls.length == 2);
          expect(calls.map((c) => c.path).toSet(), hasLength(2));
          expect(calls.every((c) => c.path.endsWith('/deactivate')), isTrue);
          if (signOut) {
            account.value = const PushSession.signedOut();
            await push.ready;
          }
        } finally {
          release.complete();
          await initial;
          await push.ready;
        }
        expect(push.hasPendingLogout, isFalse);
        if (signOut) {
          final original = calls.singleWhere(
            (r) => r.path.contains('/apps/app/'),
          );
          expect(original.path, endsWith('/deactivate'));
          expect(original.data['user_id'], 'a');
        }
      },
    );
  }

  test('an invalid profile cannot erase a same-tick logout', () async {
    final push = binding = PushKit.bind(
      session: account,
      backendClient: client,
      resolve: (s) => PushContext.fromIngest(data, userId: s.userId),
    );
    await push.ready;
    account.value = const PushSession.signedOut();
    account.value = const PushSession.user('', loginId: 'next');
    await push.ready;
    expect(push.lastError?.code, 'push_invalid_user');
    expect(calls.length, 2);
    expect(calls.last.path, endsWith('/deactivate'));
    expect(calls.last.data['user_id'], 'a');
    expect(push.hasPendingLogout, isFalse);
  });

  for (final known in [false, true]) {
    test(
      'logout during legacy adoption keeps the verified target, known=$known',
      () async {
        await SpUtil.putString('push.installation_id', 'old');
        await SpUtil.putString('push.last_synced_user_id', 'a');
        if (!known) {
          account.value = const PushSession.authenticated(loginId: 'first');
        }
        final exited = Completer<void>();
        final push = binding = PushKit.bind(
          session: account,
          backendClient: client,
          migration: PushMigration(canAdopt: () => true),
          resolve: (_) {
            Timer.run(() {
              account.value = const PushSession.signedOut();
              exited.complete();
            });
            return PushContext.fromIngest(data, userId: 'a');
          },
        );
        final initial = push.ready;
        await exited.future;
        await initial;
        await push.ready;
        expect(push.hasPendingLogout, isFalse, reason: push.lastError?.code);
        expect(calls.single.path, endsWith('/deactivate'));
        expect(calls.single.data['user_id'], 'a');
      },
    );
  }

  PushBinding start() => binding = PushKit.bind(
    session: account,
    resolve: (s) async => PushContext.fromIngest(data, userId: s.userId),
    backendClient: client,
    onForegroundMessage: (message) {
      received.add(message.id!);
    },
    onNotificationTap: (tap) {
      opened.add(tap.message.id!);
    },
  );

  test(
    'signed-in identity is recovered on resume, coalesced, and never becomes anonymous on error',
    () async {
      account.value = const PushSession.authenticated(loginId: 'known-session');
      var loads = 0;
      final pending = Completer<PushContext?>();
      final push = binding = PushKit.bind(
        session: account,
        backendClient: client,
        resolve: (s) async {
          if (++loads == 1) throw const SocketException('offline');
          return pending.future;
        },
      );
      await push.ready;
      expect(calls, isEmpty);
      expect(push.lastError?.code, 'push_identity_pending');
      for (var i = 0; i < 2; i++) {
        TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
          AppLifecycleState.paused,
        );
        TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
      }
      await Future<void>.delayed(Duration.zero);
      expect(loads, 2);
      pending.complete(PushContext.fromIngest({...data, 'user_id': 42}));
      await push.ready;
      expect(calls.single.data['user_id'], '42');
      expect(push.lastError, isNull);
      expect(loads, 2);
    },
  );

  test(
    'watch maps an existing auth notifier, ignores unrelated edits and follows explicit opt-out',
    () async {
      var user = 'a';
      var disabled = false;
      final auth = ValueNotifier(0);
      var loads = 0;
      final push = binding = PushKit.bind(
        session: PushSession.watch(
          auth,
          () => PushSession.user(user, loginId: 'session-$user'),
        ),
        backendClient: client,
        resolve: (s) {
          loads++;
          return disabled
              ? const PushContext.disabled()
              : PushContext.fromIngest(data, userId: s.userId);
        },
      );
      await push.ready;
      auth.value++;
      await push.ready;
      expect(loads, 1);
      disabled = true;
      await push.refresh();
      expect(calls.last.path, endsWith('/conditional/deactivate'));
      disabled = false;
      await push.refresh();
      expect(calls.last.data['user_id'], 'a');
      user = 'b';
      auth.value++;
      await push.ready;
      expect(calls.last.data['user_id'], 'b');
      push.dispose();
      user = 'c';
      auth.value++;
      await Future<void>.delayed(Duration.zero);
      expect(calls.last.data['user_id'], 'b');
      auth.dispose();
    },
  );

  testWidgets(
    'owned Android banner uses data fallback, checks taps and leaves business notices alone',
    (tester) async {
      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(navigatorKey: nav, home: const Scaffold()),
      );
      ScaffoldMessenger.of(
        tester.element(find.byType(Scaffold)),
      ).showSnackBar(const SnackBar(content: Text('business')));
      await tester.pump();
      await tester.runAsync(() async {
        final push = binding = PushKit.bind(
          session: account,
          backendClient: client,
          navigatorKey: nav,
          resolve: (s) => PushContext.fromIngest(data, userId: s.userId),
          onNotificationTap: (event) {
            opened.add(event.message.id!);
          },
          onForegroundMessage: (message) {
            received.add(message.id!);
          },
        );
        await push.ready;
      });
      Future<void> show(String id) async {
        await tester.runAsync(() async {
          platform.messages.add(
            PushMessage(
              provider: 'fcm',
              id: id,
              wasForeground: true,
              notification: const PushNotification(title: '  '),
              data: {
                'recipient_user_id': 'a',
                'title': 'order',
                'body': 'ready',
                'message_id': 'server-$id',
              },
            ),
          );
          await waitFor(
            () =>
                received.contains(id) &&
                calls.any(
                  (r) =>
                      r.path.endsWith('/delivered') &&
                      r.data['message_id'] == 'server-$id',
                ),
          );
        });
        await tester.pump();
        expect(find.text('order'), findsOneWidget);
        expect(find.text('ready'), findsOneWidget);
      }

      await show('one');
      final open = tester.widget<ListTile>(find.byType(ListTile)).onTap!;
      await tester.runAsync(() async {
        open();
        await waitFor(
          () =>
              opened.contains('one') &&
              calls.any((r) => r.path.endsWith('/open')),
        );
      });
      await tester.pump();
      expect(
        calls.where((r) => r.path.endsWith('/open')).single.data['message_id'],
        'server-one',
      );
      await show('dismiss');
      final staleTap = tester.widget<ListTile>(find.byType(ListTile)).onTap!;
      binding!.dismissBanner();
      binding!.dismissBanner();
      staleTap();
      await tester.pump();
      expect(find.text('order'), findsNothing);
      expect(find.text('business'), findsOneWidget);
      expect(opened, ['one']);
      await show('two');
      await tester.runAsync(() async {
        account.value = const PushSession.user('b');
        await binding!.ready;
      });
      await tester.pump();
      expect(find.text('order'), findsNothing);
      expect(find.text('business'), findsOneWidget);
    },
  );

  test(
    'upgrade reads a typed snapshot and treats an app-specific expired login as logout',
    () async {
      await SpUtil.putString('push.installation_id', 'installed');
      await SpUtil.putString('push.last_synced_user_id', 'a');
      await SpUtil.putString('push.pending_deactivate_reason', 'token_invalid');
      await SpUtil.putString('push.cached_token', 'initial');
      await SpUtil.putString('push.cached_token_provider', 'apns');
      final legacy = await PushLegacyInstallation.capture();
      expect(legacy?.installationId, 'installed');
      expect(legacy?.lastUserId, 'a');
      expect(legacy?.pendingReason, 'token_invalid');
      var sameEnvironment = true;
      final push = binding = PushKit.bind(
        session: account,
        backendClient: client,
        migration: PushMigration(
          canAdopt: () => sameEnvironment,
          businessExpiryReasons: const {'token_invalid'},
        ),
        resolve: (s) => PushContext.fromIngest(data, userId: s.userId),
      );
      await push.ready;
      expect(push.installationId, 'installed');
      expect(calls.last.data['push_token'], 'initial');
      expect(push.hasPendingLogout, isFalse);
      expect(push.lastError, isNull);
      expect(await PushLegacyInstallation.capture(), isNull);
      sameEnvironment = false;
    },
  );

  test(
    'anonymous migration requires explicit proof and refresh can replace it with a verified recipient',
    () async {
      await SpUtil.putString('push.installation_id', 'public-id');
      await SpUtil.putString('push.has_synced', 'true');
      account.value = const PushSession.authenticated(
        loginId: 'merchant-login',
      );
      String? recipient;
      expect(PushContext.fromIngest(data), isNull);
      expect(
        PushContext.fromIngest({...data, 'user_id': ' '}, allowAnonymous: true),
        isNull,
      );
      final push = binding = PushKit.bind(
        session: account,
        backendClient: client,
        migration: PushMigration(canAdoptPublic: () => true),
        resolve: (_) => PushContext.fromIngest({
          ...data,
          'user_id': recipient,
        }, allowAnonymous: true),
      );
      await push.ready;
      expect(push.hasPendingLogout, isFalse);
      expect(push.lastError, isNull);
      expect(calls.last.data['binding_mode'], 'anonymous');
      recipient = 'merchant';
      await push.refresh();
      expect(calls.last.data['user_id'], 'merchant');
      expect(calls.last.data['binding_mode'], 'login');
      expect(push.lastError, isNull);
    },
  );

  test(
    'one binding follows login, switch and logout with no manual push calls',
    () async {
      final push = start();
      await push.ready;
      expect(calls.single.path, endsWith('/conditional/upsert'));
      expect(calls.single.data['user_id'], 'a');
      account.value = const PushSession.user('b');
      await push.ready;
      expect(calls.last.data['user_id'], 'b');
      expect(calls.last.data['binding_mode'], 'login');
      account.value = const PushSession.signedOut();
      await push.ready;
      expect(calls.last.path, endsWith('/conditional/deactivate'));
      expect(push.hasPendingLogout, isFalse);
    },
  );
}

Future<void> waitFor(bool Function() condition) async {
  for (var i = 0; i < 150 && !condition(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(condition(), isTrue);
}
