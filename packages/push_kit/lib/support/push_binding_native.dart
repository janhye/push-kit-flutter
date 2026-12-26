import 'push_kit_support_config.dart';
import 'push_kit_support_service.dart';
import 'push_installation_store.dart';

Future<Map<String, String>?> readLegacyPush() =>
    PushInstallationStore.captureLegacy();

const supportsBinding = true;
PushKitSupportService startBinding(PushKitSupportConfig config) =>
    PushKitSupportService(config: config)..start();
