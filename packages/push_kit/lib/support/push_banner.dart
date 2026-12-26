import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:push_kit_platform_interface/push_kit_platform_interface.dart';

import 'push_message_formatter.dart';

/// Only owns its own overlay. Authentication errors may be shown at the same time.
final class PushBanner {
  OverlayEntry? _entry;
  Timer? _timer;
  void dismiss() {
    _timer?.cancel();
    final entry = _entry;
    _entry = null;
    entry?.remove();
    entry?.dispose();
  }

  void show(
    GlobalKey<NavigatorState> navigator,
    PushMessage message,
    VoidCallback open,
  ) {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    final overlay = navigator.currentState?.overlay;
    final content = PushMessageFormatter.foregroundContent(message);
    if (overlay == null || content == null) return;
    dismiss();
    late final OverlayEntry entry;
    entry = OverlayEntry(
      builder: (_) => Positioned(
        top: 0,
        left: 12,
        right: 12,
        child: SafeArea(
          child: Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: Card(
                child: ListTile(
                  title: Text(
                    content.title!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: content.body == null
                      ? null
                      : Text(
                          content.body!,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                        ),
                  onTap: () {
                    if (_entry != entry) return;
                    dismiss();
                    open();
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
    overlay.insert(entry);
    _entry = entry;
    _timer = Timer(const Duration(seconds: 5), dismiss);
  }
}
