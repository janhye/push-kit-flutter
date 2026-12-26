@TestOn('browser')
library;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:push_kit/push_kit.dart';

void main() {
  test(
    'same entry on web never reads storage, subscribes or loads a credential',
    () async {
      var loaded = false;
      final session = ValueNotifier<PushSession>(
        const PushSession.authenticated(loginId: 'web'),
      );
      final binding = PushKit.bind(
        session: session,
        resolve: (s) {
          loaded = true;
          return null;
        },
      );
      await binding.ready;
      session.value = const PushSession.user('web');
      await binding.refresh();
      expect(loaded, isFalse);
      expect(await PushLegacyInstallation.capture(), isNull);
      expect(binding.hasPendingLogout, isFalse);
      expect(binding.installationId, isEmpty);
      binding.dispose();
      session.dispose();
    },
  );
}
