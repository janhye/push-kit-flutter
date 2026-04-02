import 'dart:async';

import 'package:flutter/material.dart';
import 'package:push_kit_ios/push_kit_ios.dart';

void main() {
  runApp(const MyApp());
}

class MyApp extends StatefulWidget {
  const MyApp({super.key});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> {
  final PushKitIosPlugin _pushKit = PushKitIosPlugin();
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
          'permission=${info.permissionStatus.name}\n'
          'provider=${info.activeProvider ?? 'apns'}';
    } on PushKitException catch (error) {
      summary = 'iOS push init failed: ${error.code}\n${error.message}';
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
