import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:push_kit/push_kit_support.dart';

class _LocalBackend extends PushBackendClient {
  _LocalBackend({String appId = 'example'})
    : super(
        config: PushBackendConfig(
          baseUrl: 'https://example.invalid',
          tenantId: 'fixture',
          appId: appId,
          bearerTokenProvider: () => 'fixture',
        ),
      );

  final requests = <Map<String, Object?>>[];

  @override
  Future<Map<String, dynamic>> post(
    String path,
    Map<String, Object?> payload,
  ) async {
    requests.add(payload);
    return {'code': 0};
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'logout remains effective across two native services and a restart',
    (tester) async {
      final backend = _LocalBackend(appId: 'logout-example');
      final config = PushKitSupportConfig(
        backendClient: backend,
        autoRequestPermission: false,
      );
      final first = PushKitSupportService(config: config)..start();
      final second = PushKitSupportService(config: config)..start();
      await Future.wait([first.ready, second.ready]);
      final id = first.installationId;
      expect(id, isNotEmpty);
      expect(second.installationId, id);
      final logout = first.deactivateCurrentInstallation();
      first.dispose();
      await logout;
      expect(backend.requests.last['reason'], 'logout');
      backend.requests.clear();
      await second.syncRegistration();
      await second.handleBackendConfigReady();
      expect(second.installationStatus, 'deactivated');
      second.dispose();
      final restarted = PushKitSupportService(config: config)..start();
      await restarted.ready;
      expect(restarted.installationId, id);
      expect(restarted.installationStatus, 'deactivated');
      expect(backend.requests, isEmpty);
      restarted.dispose();
    },
  );

  testWidgets('native metadata and installation survive a service restart', (
    tester,
  ) async {
    final backend = _LocalBackend();
    final config = PushKitSupportConfig(
      backendClient: backend,
      autoRequestPermission: false,
    );
    final first = PushKitSupportService(config: config)..start();
    await first.ready;
    final id = first.installationId;
    final info = first.platformInfo!;
    first.dispose();
    expect(id, isNotEmpty);
    expect(info.appVersion, isNotEmpty);
    expect(info.buildNumber, isNotEmpty);
    final next = PushKitSupportService(config: config)..start();
    await next.ready;
    expect(next.installationId, id);
    next.dispose();
    expect(backend.requests, isNotEmpty);
    for (final body in backend.requests) {
      expect(body['installation_id'], id);
      expect(body['app_version'], info.appVersion);
      expect(body['build_number'], info.buildNumber);
      if (body['provider'] == 'apns' && body['push_token'] != null) {
        expect(info.apnsEnvironment, isNotNull);
        expect(body['apns_environment'], info.apnsEnvironment!.name);
      } else {
        expect(body.containsKey('apns_environment'), isFalse);
      }
    }
  });
}
