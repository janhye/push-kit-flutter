import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:push_kit/push_kit.dart';
import 'package:push_kit/push_kit_support.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sp_util/sp_util.dart';

import 'fixtures/ios_platform.dart';

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  test(
    'cold preferences are captured before a host clears its login',
    () async {
      const channel = MethodChannel(PushKitChannels.method);
      final directory = await Directory.systemTemp.createTemp('push-cold');
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => directory.path,
      );
      final ios = TestIosPlatform();
      PushKitPlatform.instance = ios;
      final requests = <http.Request>[];
      SharedPreferences.setMockInitialValues({
        'push.installation_id': 'old',
        'push.pending_deactivate_reason': 'logout',
        'push.installation_status': 'deactivated',
        'push.pending_deactivate_user_id': 'previous',
      });
      final prefs = await SharedPreferences.getInstance();
      expect(SpUtil.isInitialized(), isFalse);
      final service = PushKitSupportService(
        config: PushKitSupportConfig(
          autoRequestPermission: false,
          backendClient: PushBackendClient(
            config: PushBackendConfig(
              baseUrl: 'https://example.org',
              tenantId: 'tenant',
              appId: 'app',
              bearerTokenProvider: () => 'fixture',
            ),
            client: MockClient((r) async {
              requests.add(r);
              return http.Response('{"code":0}', 200);
            }),
          ),
        ),
      );
      addTearDown(() async {
        service.dispose();
        messenger.setMockMethodCallHandler(channel, null);
        await directory.delete(recursive: true);
      });
      service.start();
      await prefs.clear();
      await service.ready;
      expect(service.installationId, 'old');
      expect(service.installationStatus, 'deactivated');
      expect(requests.single.url.path, endsWith('/deactivate'));
      expect(jsonDecode(requests.single.body)['user_id'], 'previous');
    },
  );
}
