import 'dart:async';

import 'package:flutter/material.dart';
import 'package:push_kit_android/push_kit_android.dart';

void main() {
  runApp(const MyApp());
}

class MyApp extends StatefulWidget {
  const MyApp({super.key});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> {
  final PushKitAndroidPlugin _pushKit = PushKitAndroidPlugin();
  String _summary = 'Waiting for init...';

  @override
  void initState() {
    super.initState();
    unawaited(initPlatformState());
  }

  Future<void> initPlatformState() async {
    late final String summary;
    try {
      final info = await _pushKit.init();
      summary =
          'support=${info.supportStatus.name}\n'
          'gms=${info.gmsAvailable}\n'
          'activeProvider=${info.activeProvider ?? 'none'}';
    } on PushKitException catch (error) {
      summary = 'Android push init failed: ${error.code}\n${error.message}';
    }

    if (!mounted) return;

    setState(() {
      _summary = summary;
    });
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      home: Scaffold(
        appBar: AppBar(title: const Text('Plugin example app')),
        body: Center(child: Text(_summary)),
      ),
    );
  }
}
