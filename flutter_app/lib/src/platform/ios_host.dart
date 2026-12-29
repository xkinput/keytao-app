import 'package:flutter/services.dart';

class IosHost {
  const IosHost();
  static const channel = MethodChannel('keytao/ios');

  Future<Map<String, dynamic>> _map(
    String method, [
    Map<String, Object?>? arguments,
  ]) async {
    final result = await channel.invokeMapMethod<String, dynamic>(
      method,
      arguments,
    );
    if (result == null) {
      throw PlatformException(code: 'keytao', message: '系统未返回操作结果');
    }
    return result;
  }

  Future<Map<String, dynamic>> paths() async =>
      (await channel.invokeMapMethod<String, dynamic>('getPaths'))!;

  Future<Map<String, dynamic>> keyboardStatus() async =>
      (await channel.invokeMapMethod<String, dynamic>('keyboardStatus'))!;

  Future<Map<String, dynamic>> voiceStatus() => _map('voiceStatus');

  Future<Map<String, dynamic>> setVoiceInputEnabled(bool enabled) =>
      _map('setVoiceInputEnabled', {'enabled': enabled});

  Future<Map<String, dynamic>> requestVoicePermission() =>
      _map('requestVoicePermission');

  Future<Map<String, dynamic>> endVoiceWarmSession() =>
      _map('endVoiceWarmSession');

  Future<Map<String, dynamic>?> importLocalSchemeDirectory() =>
      channel.invokeMapMethod<String, dynamic>('importLocalSchemeDirectory');

  Future<Map<String, dynamic>?> importLocalSchemeArchive() =>
      channel.invokeMapMethod<String, dynamic>('importLocalSchemeArchive');
  Future<bool> saveSchemeZip(String path) async =>
      await channel.invokeMethod<bool>('saveSchemeZip', {'path': path}) ?? false;

  Future<Map<String, dynamic>?> importLocalSchemeSource() =>
      channel.invokeMapMethod<String, dynamic>('importLocalSchemeSource');

  Future<void> openSettings() => channel.invokeMethod<void>('openSettings');

  Future<void> openUrl(String url) =>
      channel.invokeMethod<void>('openUrl', {'url': url});

  Future<void> shareThemeFile(String fileName, String json) =>
      channel.invokeMethod<void>('shareThemeFile', {
        'fileName': fileName,
        'json': json,
      });

  Future<void> previewKeySound(String path, double volume) =>
      channel.invokeMethod<void>('previewKeySound', {
        'path': path,
        'volume': volume,
      });
}
