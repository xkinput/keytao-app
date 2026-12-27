import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../rust/api/types.dart';

const windowActionChannel = MethodChannel('ink.rea.keytao/window');

SingleActivator? closeWindowShortcutFor(BridgePlatform platform) =>
    switch (platform) {
      BridgePlatform.macOs => const SingleActivator(
        LogicalKeyboardKey.keyW,
        meta: true,
        includeRepeats: false,
      ),
      BridgePlatform.windows || BridgePlatform.linux => const SingleActivator(
        LogicalKeyboardKey.keyW,
        control: true,
        includeRepeats: false,
      ),
      _ => null,
    };

/// Asked before [closeCurrentWindow] closes the window of the App. False keeps
/// it open.
Future<bool> Function()? mayCloseCurrentWindow;

Future<void> closeCurrentWindow() async {
  if (mayCloseCurrentWindow case final ask?) {
    if (!await ask()) return;
  }
  try {
    await windowActionChannel.invokeMethod<void>('closeWindow');
  } on Object catch (_) {}
}
