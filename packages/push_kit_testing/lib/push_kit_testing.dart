/// Test-only adapters. No live credentials or provider traffic.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:push_kit/push_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sp_util/sp_util.dart';

typedef PushTestRequest = ({Uri uri, Map<String, dynamic> body});

/// One isolated install per test. Bind again on the same fixture to simulate
/// restarting the app with persistent storage and the same server.
final class PushFixture extends PushKitPlatform {
  PushFixture._(this.provider);
  final String provider;
  final messages = StreamController<PushMessage>.broadcast();
  final taps = StreamController<PushTapEvent>.broadcast();
  final refresh = StreamController<PushTokenResult>.broadcast();
  final requests = <PushTestRequest>[];
  final _installations = <String, _Installation>{};
  bool offline = false;
  bool loseNextReply = false;
  bool presenting = false;
  String? _last;
  String? get owner => _installations[_last]?.owner;
  Iterable<Map<String, dynamic>> get stops => requests
      .where((r) => r.uri.path.endsWith('/deactivate'))
      .map((r) => r.body);
  Iterable<Map<String, dynamic>> get registrations =>
      requests.where((r) => r.uri.path.endsWith('/upsert')).map((r) => r.body);
  FutureOr<http.Response?> Function(PushTestRequest request)? intercept;

  static Future<PushFixture> install({
    String provider = 'apns',
    Map<String, String> legacy = const {},
  }) async {
    final messenger =
        TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
    const channel = MethodChannel(PushKitChannels.method);
    final original = PushKitPlatform.instance;
    final fixture = PushFixture._(provider);
    final directory = await Directory.systemTemp.createTemp('push-kit-test-');
    addTearDown(() async {
      PushKitPlatform.instance = original;
      messenger.setMockMethodCallHandler(channel, null);
      await fixture.messages.close();
      await fixture.refresh.close();
      await fixture.taps.close();
      await SpUtil.clear();
      try {
        await directory.delete(recursive: true);
      } on PathNotFoundException {
        // An atomic receipt write can rename a child during traversal.
        if (await directory.exists()) await directory.delete(recursive: true);
      }
    });
    // This package is a dev-only test harness for host Flutter tests.
    // ignore: invalid_use_of_visible_for_testing_member
    FlutterSecureStorage.setMockInitialValues({});
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({});
    await SpUtil.getInstance();
    await SpUtil.clear();
    for (final entry in legacy.entries) {
      await SpUtil.putString(entry.key, entry.value);
    }
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getPushStorageDirectory') return directory.path;
      if (call.method == 'updatePushPresentation') {
        fixture.presenting = call.arguments['active'] == true;
      }
      return null;
    });
    PushKitPlatform.instance = fixture;
    return fixture;
  }

  @override
  Stream<PushMessage> get onMessage => messages.stream;
  @override
  Stream<PushTapEvent> get onNotificationTap => taps.stream;
  @override
  Stream<PushTokenResult> get onTokenRefresh => refresh.stream;
  @override
  Future<PushPlatformInfo> getPlatformInfo() async => PushPlatformInfo.fromMap({
    'platform': provider == 'apns' ? 'ios' : 'android',
    'activeProvider': provider,
    if (provider == 'apns') 'apnsEnvironment': 'production',
    'permissionStatus': 'authorized',
    'supportStatus': 'supported',
  });
  @override
  Future<PushTokenResult> getToken() async => PushTokenResult.fromMap({
    'provider': provider,
    'available': true,
    'supportStatus': 'supported',
    'lastUpdatedAt': DateTime.now().millisecondsSinceEpoch,
    'token': 'initial',
    if (provider == 'apns') 'apnsEnvironment': 'production',
  });

  PushContext? resolve(PushSession session) => PushContext.fromIngest({
    'base_url': 'https://push.example.test',
    'tenant_id': 'test',
    'app_id': 'app',
    'ingest_token': 'test-ingest',
    'user_id': session.userId,
  }, allowAnonymous: session.active && session.userId == null);

  late final client = PushBackendClient(
    config: PushBackendConfig(baseUrl: '', tenantId: '', appId: ''),
    client: MockClient((http.Request request) async {
      final r = (
        uri: request.url,
        body: jsonDecode(request.body) as Map<String, dynamic>,
      );
      requests.add(r);
      if (offline) return http.Response('', 503);
      final custom = await intercept?.call(r);
      if (custom != null) return custom;
      if (r.uri.path.contains('/events/')) return _success({});
      if (!r.uri.path.contains('/installations/conditional/')) {
        return http.Response('', 404);
      }
      final scope =
          r.uri.resolve('.').toString() + r.body['installation_id'].toString();
      _last = scope;
      final response = _installations
          .putIfAbsent(scope, _Installation.new)
          .accept(r);
      if (loseNextReply) {
        loseNextReply = false;
        return http.Response('', 503);
      }
      return response;
    }),
  );
}

http.Response _success(Map<String, dynamic> data) =>
    http.Response(jsonEncode({'code': 0, 'data': data}), 200);

/// Simulate conditional writes and replay, independent of the SDK's local state.
final class _Installation {
  String? owner;
  int version = 0;
  bool active = false;
  final _receipts = <String, ({String request, Map<String, dynamic> result})>{};

  http.Response accept(PushTestRequest r) {
    final body = r.body;
    final operation = body['operation_id'];
    final expected = body['expected_binding_version'];
    if (operation is! String || expected is! int) return http.Response('', 400);
    final op = r.uri.pathSegments.last;
    final encoded = jsonEncode([op, body]);
    if (_receipts[operation] case final receipt?) {
      if (encoded != receipt.request) {
        return http.Response('{"code":4091003}', 409);
      }
      return _success({
        ...receipt.result,
        'replayed': true,
        'current_binding_version': version,
      });
    }
    final stop = op == 'deactivate';
    if (stop && version == 0) return http.Response('{"code":4001004}', 404);
    final user = body['user_id'] as String?;
    String result;
    if (expected != version) {
      result = 'version_mismatch';
    } else if (stop) {
      if (user != null && owner != null && user != owner) {
        result = 'user_mismatch';
      } else if (body['reason'] == 'token_invalid') {
        result = 'token_invalid';
      } else {
        result = active ? 'deactivated' : 'already_deactivated';
        version++;
        active = false;
        owner = null;
      }
    } else {
      if (!active ||
          body['binding_mode'] != null ||
          user != null && user != owner) {
        version++;
      }
      active = true;
      owner = body['binding_mode'] == 'anonymous' ? null : user ?? owner;
      result = 'applied';
    }
    final data = <String, dynamic>{
      'installation_id': body['installation_id'],
      'binding_version': version,
      'result': result,
      if (stop) ...{
        'processed': true,
        'installation_deactivated': !active,
      } else ...{
        'registered': result == 'applied',
        'synced': result == 'applied',
        'token_accepted': result == 'applied' && body['push_token'] != null,
        'user_bound': owner != null,
      },
    };
    _receipts[operation] = (request: encoded, result: data);
    return _success(data);
  }
}
