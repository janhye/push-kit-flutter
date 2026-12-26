import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:push_kit/push_kit.dart';
import 'package:push_kit/push_kit_support.dart' show PushBackendScopedPost;
import 'package:push_kit_testing/push_kit_testing.dart';

Future<void> waitFor(bool Function() condition) async {
  for (var i = 0; i < 200 && !condition(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(condition(), isTrue);
}

void main() {
  for (final personal in [true, false]) {
    test(
      'a pending profile cannot override an explicit recipient choice, personal=$personal',
      () async {
        final device = await PushFixture.install();
        final auth = ValueNotifier<PushSession>(
          const PushSession.authenticated(loginId: 'login'),
        );
        final known = personal
            ? const PushSession.user('a', loginId: 'login')
            : const PushSession.anonymous(loginId: 'login');
        final old = personal
            ? const PushSession.anonymous()
            : const PushSession.user('a');
        final pending = Completer<PushContext?>();
        final started = Completer<void>();
        var loads = 0;
        final push = PushKit.bind(
          session: auth,
          backendClient: device.client,
          resolve: (s) {
            if (++loads != 2) return device.resolve(known);
            started.complete();
            return pending.future;
          },
        );
        addTearDown(push.dispose);
        await push.ready;
        final refresh = push.refresh();
        await started.future;
        auth.value = known;
        pending.complete(device.resolve(old));
        await refresh;
        expect(device.owner, known.userId);
        expect(
          device.registrations.any(
            (r) => r['binding_mode'] == (personal ? 'anonymous' : 'login'),
          ),
          isFalse,
        );
        await push.refresh();
        expect(device.owner, known.userId);
        expect(device.presenting, isTrue);
      },
    );
  }
  test(
    'publishing an already resolved profile is a no-op for the same login',
    () async {
      final device = await PushFixture.install();
      final auth = ValueNotifier<PushSession>(
        const PushSession.authenticated(loginId: 'login'),
      );
      var calls = 0;
      final push = PushKit.bind(
        session: auth,
        resolve: (s) =>
            ++calls == 1 ? device.resolve(const PushSession.user('a')) : null,
        backendClient: device.client,
      );
      addTearDown(push.dispose);
      await push.ready;
      auth.value = const PushSession.user('a', loginId: 'login');
      await push.ready;
      expect(calls, 1);
      expect(push.lastError, isNull);
      expect(device.presenting, isTrue);
    },
  );
  for (final lost in [true, false]) {
    test(
      'retry the exact exit while a switch is unresolved after restart, login applied=$lost',
      () async {
        final device = await PushFixture.install();
        final auth = ValueNotifier<PushSession>(
          const PushSession.user('a', loginId: 'a'),
        );
        PushBinding start() => PushKit.bind(
          session: auth,
          resolve: device.resolve,
          backendClient: device.client,
        );
        final first = start();
        await first.ready;
        expect(device.owner, 'a');
        device.offline = !lost;
        device.loseNextReply = lost;
        device.intercept = (request) => request.uri.path.endsWith('/deactivate')
            ? http.Response('', 503)
            : null;
        auth.value = const PushSession.user('b', loginId: 'b');
        await first.ready;
        expect(first.hasPendingLogout, isTrue);
        final exit = device.stops.single;
        expect(device.owner, lost ? 'b' : 'a');
        first.dispose();
        device.offline = false;
        device.intercept = null;
        auth.value = const PushSession.authenticated(loginId: 'b');
        final next = start();
        addTearDown(next.dispose);
        await next.ready;
        expect(device.owner, lost ? 'b' : null);
        expect(device.stops.length, 2);
        expect(device.stops.last, exit);
        expect(device.presenting, isFalse);
        auth.value = const PushSession.user('b', loginId: 'b');
        await next.ready;
        expect(device.owner, 'b');
        expect(next.hasPendingLogout, isFalse);
      },
    );
  }
  for (final invalidId in ['wrong', '']) {
    test(
      'a rejected identity still retries an unrelated durable exit, id=$invalidId',
      () async {
        final device = await PushFixture.install();
        final auth = ValueNotifier<PushSession>(
          const PushSession.user('a', loginId: 'first'),
        );
        PushBinding start() => PushKit.bind(
          session: auth,
          backendClient: device.client,
          resolve: (s) => s.userId == 'a'
              ? PushContext.fromIngest({
                  'base_url': 'https://previous.example.test',
                  'tenant_id': 'test',
                  'app_id': 'previous',
                  'ingest_token': 'old-ingest',
                }, userId: 'a')
              : device.resolve(s),
        );
        final first = start();
        await first.ready;
        device.intercept = (request) => request.uri.path.endsWith('/deactivate')
            ? http.Response('', 503)
            : null;
        auth.value = const PushSession.user('b', loginId: 'second');
        await first.ready;
        expect(first.hasPendingLogout, isTrue);
        final stop = device.stops.single;
        expect(stop['user_id'], 'a');
        first.dispose();
        device.intercept = null;
        auth.value = PushSession.user(invalidId, loginId: 'second');
        final next = start();
        addTearDown(next.dispose);
        await next.ready;
        expect(
          next.lastError?.code,
          invalidId.isEmpty ? 'push_invalid_user' : 'push_identity_conflict',
        );
        expect(device.presenting, isFalse);
        expect(device.registrations.map((r) => r['user_id']), ['a', 'b']);
        expect(device.stops, [stop, stop]);
        expect(device.requests.last.uri.host, 'previous.example.test');
        expect(next.hasPendingLogout, isFalse);
      },
    );
  }

  test(
    'a logout started during adoption is replayable after an offline restart',
    () async {
      final device = await PushFixture.install(
        legacy: const {
          'push.installation_id': 'old',
          'push.last_synced_user_id': 'a',
        },
      );
      final auth = ValueNotifier<PushSession>(const PushSession.user('a'));
      await device.client.postTo(
        device.resolve(auth.value)!.backend!,
        PushBackendClient.conditionalUpsertPath,
        {
          'installation_id': 'old',
          'user_id': 'a',
          'expected_binding_version': 0,
          'operation_id': 'legacy-registration',
          'binding_mode': 'login',
        },
      );
      expect(device.owner, 'a');
      final exited = Completer<void>();
      device.offline = true;
      final first = PushKit.bind(
        session: auth,
        backendClient: device.client,
        migration: PushMigration(canAdopt: () => true),
        resolve: (s) {
          Timer.run(() {
            auth.value = const PushSession.signedOut();
            exited.complete();
          });
          return device.resolve(s);
        },
      );
      final initial = first.ready;
      await exited.future;
      await initial;
      await first.ready;
      expect(first.hasPendingLogout, isTrue);
      final original = device.stops.single;
      first.dispose();
      device.offline = false;
      final next = PushKit.bind(
        session: auth,
        backendClient: device.client,
        resolve: (_) => null,
      );
      addTearDown(next.dispose);
      await next.ready;
      expect(device.stops.take(2), [original, original]);
      expect(device.stops.last['expected_binding_version'], 1);
      expect(device.owner, isNull);
      expect(next.hasPendingLogout, isFalse);
    },
  );

  test('simulated token invalidation preserves the binding', () async {
    final device = await PushFixture.install();
    final auth = ValueNotifier<PushSession>(const PushSession.user('a'));
    final push = PushKit.bind(
      session: auth,
      resolve: device.resolve,
      backendClient: device.client,
    );
    addTearDown(push.dispose);
    await push.ready;
    final reply = await device.client.postTo(
      device.resolve(auth.value)!.backend!,
      PushBackendClient.conditionalDeactivatePath,
      {
        'installation_id': push.installationId,
        'user_id': 'a',
        'reason': 'token_invalid',
        'expected_binding_version': 1,
        'operation_id': 'invalidate-test',
        'deactivated_at': DateTime.utc(2026, 1, 1).toIso8601String(),
      },
    );
    expect(reply['data']['result'], 'token_invalid');
    expect(reply['data']['binding_version'], 1);
    expect(reply['data']['installation_deactivated'], isFalse);
    expect(device.owner, 'a');
  });
  test(
    'a rejected credential pauses native presentation until reverified',
    () async {
      final device = await PushFixture.install();
      final auth = ValueNotifier<PushSession>(const PushSession.user('a'));
      var lookups = 0;
      final push = PushKit.bind(
        session: auth,
        backendClient: device.client,
        resolve: (s) {
          if (++lookups == 3) return null;
          return device.resolve(s);
        },
      );
      addTearDown(push.dispose);
      await push.ready;
      expect(device.presenting, isTrue);
      device.intercept = (_) => http.Response('{"code":4011001}', 401);
      await push.refresh();
      expect(lookups, 3);
      expect(push.lastError?.code, 'push_config_pending');
      expect(device.presenting, isFalse);
      device.intercept = null;
      await push.refresh();
      expect(push.lastError, isNull);
      expect(device.presenting, isTrue);
    },
  );
  test(
    'an unresolved login retries the durable offline logout on restart',
    () async {
      final device = await PushFixture.install();
      final auth = ValueNotifier<PushSession>(
        const PushSession.user('a', loginId: 'session-a'),
      );
      PushBinding start() => PushKit.bind(
        session: auth,
        resolve: device.resolve,
        backendClient: device.client,
      );
      final first = start();
      await first.ready;
      expect(device.owner, 'a');
      device.offline = true;
      auth.value = const PushSession.signedOut();
      await first.ready;
      expect(first.hasPendingLogout, isTrue);
      first.dispose();
      device.offline = false;
      auth.value = const PushSession.authenticated(loginId: 'session-b');
      final next = start();
      addTearDown(next.dispose);
      await next.ready;
      expect(device.owner, isNull);
      expect(device.stops.last, device.stops.first);
      expect(next.hasPendingLogout, isFalse);
      expect(next.lastError?.code, 'push_identity_pending');
      expect(device.presenting, isFalse);
      expect(device.registrations.length, 1);
    },
  );

  test(
    'watch distinguishes successive logins before the recipient is known',
    () async {
      final device = await PushFixture.install(provider: 'fcm');
      final auth = ValueNotifier('a');
      final blocked = Completer<PushContext?>();
      final resolving = Completer<void>();
      final opened = <String?>[];
      final received = <String?>[];
      final push = PushKit.bind(
        session: PushSession.watch(
          auth,
          () => PushSession.authenticated(loginId: auth.value),
        ),
        backendClient: device.client,
        resolve: (s) {
          if (s.loginId == 'b') {
            resolving.complete();
            return blocked.future;
          }
          return device.resolve(PushSession.user(s.loginId!));
        },
        onForegroundMessage: (msg) {
          received.add(msg.id);
        },
        onNotificationTap: (tap) {
          opened.add(tap.message.id);
        },
      );
      addTearDown(push.dispose);
      await push.ready;
      expect(device.owner, 'a');
      auth.value = 'b';
      await resolving.future;
      // The exit must already be durable, but the server can still be
      // processing it when the next identity lookup starts.
      expect(device.presenting, isFalse);
      expect(push.hasPendingLogout || device.owner == null, isTrue);
      const previous = PushMessage(
        provider: 'fcm',
        id: 'during-switch',
        data: {'recipient_user_id': 'a'},
        wasForeground: true,
      );
      device.messages.add(previous);
      device.taps.add(
        PushTapEvent(message: previous, rawPayload: previous.data),
      );
      await waitFor(() => device.owner == null && !push.hasPendingLogout);
      expect(opened, isEmpty);
      expect(received, isEmpty);
      auth.value = 'c';
      await push.ready;
      blocked.complete(device.resolve(const PushSession.user('b')));
      for (final id in ['a', 'b', 'c']) {
        final msg = PushMessage(
          provider: 'fcm',
          id: id,
          data: {'recipient_user_id': id},
          wasForeground: true,
        );
        device.messages.add(msg);
        device.taps.add(PushTapEvent(message: msg, rawPayload: msg.data));
      }
      final receipts = device.requests.where(
        (r) => r.uri.path.contains('/events/'),
      );
      await waitFor(() => receipts.length >= 2);
      await push.ready;
      expect(device.owner, 'c');
      expect(device.registrations.map((r) => r['user_id']), ['a', 'c']);
      expect(receipts.map((r) => r.body['user_id']), ['c', 'c']);
      expect(receipts.map((r) => r.body['message_id']), ['c', 'c']);
      expect(received, ['c']);
      expect(opened, ['c']);
    },
  );

  test(
    'a lost logout reply is replayed and a login by the same user binds again',
    () async {
      final device = await PushFixture.install();
      final auth = ValueNotifier<PushSession>(
        const PushSession.user('a', loginId: 'first'),
      );
      final push = PushKit.bind(
        session: auth,
        resolve: device.resolve,
        backendClient: device.client,
      );
      addTearDown(push.dispose);
      await push.ready;
      device.loseNextReply = true;
      auth.value = const PushSession.signedOut();
      await push.ready;
      expect(push.hasPendingLogout, isTrue);
      expect(device.owner, isNull);
      await push.refresh();
      expect(device.stops.last, device.stops.first);
      expect(push.hasPendingLogout, isFalse);
      auth.value = const PushSession.user('a', loginId: 'second');
      await push.ready;
      expect(device.owner, 'a');
      expect(device.presenting, isTrue);
      expect(
        device.registrations.last['operation_id'],
        isNot(device.registrations.first['operation_id']),
      );
    },
  );
  test(
    'offline logout survives restart and reuses the original operation',
    () async {
      final device = await PushFixture.install(
        legacy: {
          'push.installation_id': 'previous',
          'push.last_synced_user_id': 'a',
        },
      );
      final auth = ValueNotifier<PushSession>(const PushSession.user('a'));
      PushBinding start() => PushKit.bind(
        session: auth,
        backendClient: device.client,
        resolve: device.resolve,
        migration: PushMigration(canAdopt: () => true),
      );
      final first = start();
      await first.ready;
      expect(device.owner, 'a');
      expect(first.installationId, 'previous');
      device.offline = true;
      auth.value = const PushSession.signedOut();
      await first.ready;
      expect(first.hasPendingLogout, isTrue);
      expect(device.presenting, isFalse);
      first.dispose();
      device.offline = false;
      final next = start();
      addTearDown(next.dispose);
      await next.ready;
      expect(device.owner, isNull);
      expect(next.hasPendingLogout, isFalse);
      expect(device.stops.last, device.stops.first);
      expect(device.stops.length, greaterThan(1));
      auth.value = const PushSession.user('b');
      await next.ready;
      expect(next.installationId, 'previous');
      expect(device.owner, 'b');
    },
  );
}
