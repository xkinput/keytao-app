import 'dart:async';
import 'dart:io';

import '../platform/android_host.dart';
import '../platform/ios_host.dart';
import '../rust/api/core.dart' as core;
import '../rust/api/timing.dart';
import '../rust/api/types.dart';
import '../rust/frb_generated.dart';
import 'controller.dart';
import 'operation_timing.dart';

const _desktopCommands = {
  '--deploy',
  '--reload',
  '--disable-engine',
  '--enable-engine',
};

Future<int?> runDesktopCommand(List<String> args) async {
  if (Platform.isAndroid ||
      Platform.isIOS ||
      !args.any(_desktopCommands.contains)) {
    return null;
  }
  if (args.length != 1) {
    stderr.writeln(
      'Usage: keytao-app --deploy | --reload | --disable-engine | --enable-engine',
    );
    return 64;
  }
  try {
    await RustLib.init();
    await core.initCore(config: await bridgeConfig(hostPlatform()));
    if (args.single == '--deploy' || args.single == '--reload') {
      final result = await core.deployDefault();
      if (!result.success) throw StateError(result.message);
      stdout.writeln(result.message);
      if (result.warning case final warning?) stderr.writeln(warning);
    } else {
      final enabled = args.single == '--enable-engine';
      await core.setInputEngineEnabled(enabled: enabled);
      stdout.writeln(enabled ? 'Input engine enabled.' : 'Input engine disabled.');
    }
    return 0;
  } catch (failure) {
    stderr.writeln(errorText(failure));
    return 1;
  }
}

// iOS build names must be numeric, so its build passes the full version here.
const appVersion = String.fromEnvironment(
  'KEYTAO_VERSION',
  defaultValue: String.fromEnvironment('FLUTTER_BUILD_NAME'),
);

BridgePlatform hostPlatform() => switch (Platform.operatingSystem) {
  'macos' => BridgePlatform.macOs,
  'windows' => BridgePlatform.windows,
  'linux' => BridgePlatform.linux,
  'android' => BridgePlatform.android,
  'ios' => BridgePlatform.ios,
  _ => throw UnsupportedError(
    'Unsupported platform: ${Platform.operatingSystem}',
  ),
};

/// Removes any legacy `startup-snapshot.json` left by an earlier build.
Future<void> deleteLegacyStartupSnapshot(String dataDir) async {
  if (dataDir.isEmpty) return;
  final sep = Platform.pathSeparator;
  for (final name in const ['startup-snapshot.json', 'startup-snapshot.json.tmp']) {
    try {
      await File('$dataDir$sep$name').delete();
    } catch (_) {}
  }
}

Future<BridgeInfo> initializeBridge(BridgePlatform platform) async {
  final stopwatch = Stopwatch()..start();
  if (!RustLib.instance.initialized) await RustLib.init();
  final rustLibInitUs = stopwatch.elapsedMicroseconds;
  stopwatch.reset();
  final config = await bridgeConfig(platform);
  unawaited(deleteLegacyStartupSnapshot(config.dataDir));
  final bridgeConfigUs = stopwatch.elapsedMicroseconds;
  stopwatch.reset();
  final info = await core.initCore(config: config);
  if (platform != BridgePlatform.android && platform != BridgePlatform.ios) {
    recordBootstrapTimings(
      rustLibInitUs: rustLibInitUs,
      bridgeConfigUs: bridgeConfigUs,
      initCoreUs: stopwatch.elapsedMicroseconds,
    );
    enableAppOperationTiming();
  }
  if (platform == BridgePlatform.android) await const AndroidHost().adoptAppLogger();
  return info;
}

Future<BridgeConfig> bridgeConfig(
  BridgePlatform platform, {
  Map<String, String>? environment,
  String? resolvedExecutable,
}) async {
  final env = environment ?? Platform.environment;
  final executable = resolvedExecutable ?? Platform.resolvedExecutable;
  final BridgeConfig config;
  if (platform == BridgePlatform.android) {
    final paths = await const AndroidHost().paths();
    config = BridgeConfig(
      dataDir: paths['dataDir'] as String,
      cacheDir: paths['cacheDir'] as String,
      resourceDir: paths['dataDir'] as String,
      userRootOverride: paths['keytaoRoot'] as String,
      inputHabitsDirOverride: paths['inputHabitsDir'] as String?,
      appVersion: appVersion,
      platform: platform,
    );
  } else if (platform == BridgePlatform.macOs) {
    final home = env['HOME'];
    if (home == null || !home.startsWith('/')) throw StateError('无法读取用户目录');
    final data = Directory(
      '$home/Library/Application Support/ink.rea.keytao-app',
    );
    final cache = Directory('$home/Library/Caches/ink.rea.keytao-app');
    await data.create(recursive: true);
    await cache.create(recursive: true);
    config = BridgeConfig(
      dataDir: data.path,
      cacheDir: cache.path,
      resourceDir: File(executable).parent.uri
          .resolve('../Resources')
          .toFilePath(),
      appVersion: appVersion,
      platform: platform,
    );
  } else if (platform == BridgePlatform.ios) {
    final paths = await const IosHost().paths();
    config = BridgeConfig(
      dataDir: paths['dataDir'] as String,
      cacheDir: paths['cacheDir'] as String,
      resourceDir: paths['dataDir'] as String,
      userRootOverride: paths['userRoot'] as String,
      appVersion: appVersion,
      platform: platform,
    );
  } else if (platform == BridgePlatform.windows) {
    final local = env['LOCALAPPDATA'];
    if (local == null || local.isEmpty) {
      throw StateError('LOCALAPPDATA is unavailable');
    }
    // Tauri app_local_data_dir and app_cache_dir both use LocalAppData.
    final data = '$local\\ink.rea.keytao-app';
    config = BridgeConfig(
      dataDir: data,
      cacheDir: data,
      resourceDir: executable.substring(
        0,
        executable.lastIndexOf(RegExp(r'[/\\]')),
      ),
      appVersion: appVersion,
      platform: platform,
    );
  } else {
    String xdg(String key, String fallback) {
      final value = env[key];
      if (value != null && value.startsWith('/')) return value;
      final home = env['HOME'];
      if (home == null || !home.startsWith('/')) {
        throw StateError('HOME is unavailable');
      }
      return '$home/$fallback';
    }

    config = BridgeConfig(
      dataDir: '${xdg('XDG_DATA_HOME', '.local/share')}/ink.rea.keytao-app',
      cacheDir: '${xdg('XDG_CACHE_HOME', '.cache')}/ink.rea.keytao-app',
      // Dart resolves executable symlinks through the OS; a wrapper execs this
      // binary too, so resources stay beside /usr/lib/KeyTao/keytao-app.
      resourceDir: File(executable).parent.path,
      appVersion: appVersion,
      platform: platform,
    );
  }
  return config;
}
