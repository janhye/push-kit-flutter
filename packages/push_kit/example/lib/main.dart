import 'dart:async';

import 'package:flutter/material.dart';
import 'package:push_kit/push_kit.dart';

void main() {
  runApp(const MyApp());
}

class MyApp extends StatefulWidget {
  const MyApp({super.key});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> {
  final PushKit _pushKit = PushKit.instance;
  String _summary = 'Waiting for init...';

  @override
  void initState() {
    super.initState();
    unawaited(initPlatformState());
  }

  Future<void> initPlatformState() async {
    late final String summary;
    try {
      final PushPlatformInfo info = await _pushKit.init();
      final PushTokenResult token = await _pushKit.getToken();
      summary =
          'support=${info.supportStatus.name}\n'
          'platform=${info.platform.name}\n'
          'provider=${info.activeProvider ?? token.provider ?? 'none'}\n'
          'tokenAvailable=${token.available}';
    } on PushKitException catch (error) {
      summary = 'Push init failed: ${error.code}\n${error.message}';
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
