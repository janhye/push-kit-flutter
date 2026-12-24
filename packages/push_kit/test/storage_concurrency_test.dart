import 'dart:io';
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:push_kit/support/push_storage_lock.dart';

Future<void> increment(String path) => Isolate.run(() async {
  final root = Directory(path);
  final file = File('$path/value');
  for (var index = 0; index < 5; index++) {
    await PushStorageLock.run(root, () async {
      final value = int.parse(await file.readAsString());
      await Future<void>.delayed(Duration.zero);
      final next = await File(
        '$path/next',
      ).writeAsString('${value + 1}', flush: true);
      await next.rename(file.path);
    });
  }
});

void main() {
  test(
    'concurrent isolates serialize writes across atomic file replacement',
    () async {
      final root = await Directory.systemTemp.createTemp('push-isolates');
      addTearDown(() => root.delete(recursive: true));
      final file = await File('${root.path}/value').writeAsString('0');
      await Future.wait(List.generate(4, (_) => increment(root.path)));
      expect(await file.readAsString(), '20');
    },
  );
}
