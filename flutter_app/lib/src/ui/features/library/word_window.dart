import 'package:flutter/services.dart';

import '../../../app/controller.dart';

/// The small windows for a single word: adding one, and changing a candidate.
const quickAddChannel = MethodChannel('ink.rea.keytao/quick-add');

Future<bool> openWordActionWindow(
  AppController controller, {
  required String package,
  String action = 'add_user_word',
  String? schema,
  String? word,
  String? code,
}) async {
  if (controller.isIos) return false;
  try {
    final saved = await quickAddChannel.invokeMethod<bool>('open', {
      'action': action,
      'packageKey': package,
      'schema': ?schema,
      'word': ?word,
      'code': ?code,
    });
    if (saved == true) controller.didSaveInQuickAddWindow(package);
    return true;
  } on MissingPluginException {
    return false;
  } on PlatformException catch (error) {
    controller.showToast(error.message ?? '无法打开词条窗口');
    return true;
  }
}
