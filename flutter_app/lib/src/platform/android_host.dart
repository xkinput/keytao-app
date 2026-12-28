import 'dart:async';

import 'package:flutter/services.dart';

import '../rust/api/types.dart' show InstallProgressDto;

class AndroidHost {
  const AndroidHost();
  static const _channel = MethodChannel('keytao/android');
  static final StreamController<InstallProgressDto> _progress =
      StreamController<InstallProgressDto>.broadcast(
        onListen: () => _channel.setMethodCallHandler((call) async {
          if (call.method != 'installProgress') return;
          final value = Map<String, dynamic>.from(call.arguments as Map);
          _progress.add(
            InstallProgressDto(
              stage: value['stage'] as String,
              percent: (value['percent'] as num).toInt(),
              message: value['message'] as String,
            ),
          );
        }),
        onCancel: () => _channel.setMethodCallHandler(null),
      );

  Stream<InstallProgressDto> get installProgress => _progress.stream;

  Future<Map<String, dynamic>> _map(
    String method, [
    Map<String, Object?>? arguments,
  ]) async {
    final result = await _channel.invokeMapMethod<String, dynamic>(
      method,
      arguments,
    );
    if (result == null) {
      throw PlatformException(code: 'keytao', message: '系统未返回操作结果');
    }
    return result;
  }

  Future<Map<String, dynamic>> paths() => _map('paths');
  Future<Map<String, dynamic>> imeStatus() => _map('imeStatus');
  Future<bool> syncSystemPalette() async {
    try {
      return await _channel.invokeMethod<bool>('syncSystemPalette') ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<Map<String, dynamic>> voiceInputStatus() => _map('voiceInputStatus');
  Future<Map<String, dynamic>> setVoiceInputEnabled(bool enabled) =>
      _map('setVoiceInputEnabled', {'enabled': enabled});
  Future<Map<String, dynamic>> requestVoicePermission() =>
      _map('requestVoicePermission');
  Future<Map<String, dynamic>> setVoiceEngine(String? component) =>
      _map('setVoiceEngine', {'component': component});
  Future<void> openVoiceModelSettings() =>
      _channel.invokeMethod<void>('openVoiceModelSettings');
  Future<Map<String, dynamic>> storagePermissionStatus() =>
      _map('storagePermissionStatus');
  Future<void> openStoragePermissionSettings() =>
      _channel.invokeMethod<void>('openStoragePermissionSettings');
  Future<void> openInputMethodSettings() =>
      _channel.invokeMethod<void>('openInputMethodSettings');
  Future<void> showInputMethodPicker() =>
      _channel.invokeMethod<void>('showInputMethodPicker');
  Future<void> resetKeyboardLayout() =>
      _channel.invokeMethod<void>('resetKeyboardLayout');
  Future<void> setKeyboardFlushBottom(bool enabled) =>
      _channel.invokeMethod<void>('setKeyboardFlushBottom', {'enabled': enabled});
  Future<Map<String, dynamic>?> importLocalSchemeDirectory() =>
      _channel.invokeMapMethod<String, dynamic>('importLocalSchemeDirectory');
  Future<Map<String, dynamic>?> importLocalSchemeArchive() =>
      _channel.invokeMapMethod<String, dynamic>('importLocalSchemeArchive');
  Future<Map<String, dynamic>?> pickFontFiles() =>
      _channel.invokeMapMethod<String, dynamic>('pickFontFiles');
  Future<bool> saveSchemeZip(String path) async =>
      await _channel.invokeMethod<bool>('saveSchemeZip', {'path': path}) ?? false;
  Future<Map<String, dynamic>> smartExtractZipToPrivate(String zipPath) =>
      _map('smartExtractZipToPrivate', {'zipPath': zipPath});
  Future<Map<String, dynamic>> deployImeData() => _map('deployImeData');
  Future<void> prepareRimeData() =>
      _channel.invokeMethod<void>('prepareRimeData');
  Future<void> adoptAppLogger() =>
      _channel.invokeMethod<void>('adoptAppLogger');
  Future<void> openUrl(String url) =>
      _channel.invokeMethod<void>('openUrl', {'url': url});
  Future<String> appUpdateSource() async =>
      await _channel.invokeMethod<String>('appUpdateSource') ?? 'link';
  Future<bool> openAppUpdatePackage(String path, String version) async =>
      await _channel.invokeMethod<bool>('openAppUpdatePackage', {
        'path': path,
        'version': version,
      }) ??
      false;
  Future<Map<String, dynamic>?> shareRuntimeLog() =>
      _channel.invokeMapMethod<String, dynamic>('shareRuntimeLog');
  Future<void> shareThemeFile(String fileName, String json) =>
      _channel.invokeMethod<void>('shareThemeFile', {
        'fileName': fileName,
        'json': json,
      });
  Future<bool> previewKeySound(String path, double volume) async =>
      await _channel.invokeMethod<bool>('previewKeySound', {
        'path': path,
        'volume': volume.clamp(0.0, 1.0),
      }) ??
      false;
}
