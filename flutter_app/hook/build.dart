import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:flutter_rust_bridge_hooks/flutter_rust_bridge_hooks.dart';

// The bridge links keytao-app-core -> keytao-core -> librime. Hooks run with a
// scrubbed environment, so the vendored Rime SDK is passed to Cargo explicitly,
// and Android/Windows shared libraries are bundled as code assets. The macOS Runner
// build phase bundles librime and its plugins directly in Contents/Frameworks.
void main(List<String> args) async {
  await build(args, (input, output) async {
    final vendor = Directory.fromUri(
      input.packageRoot.resolve('../vendor/librime/'),
    );
    final code = input.config.code;
    // librime-sys runs bindgen against the NDK sysroot; the NDK root is five levels
    // above the clang Flutter configured (toolchains/llvm/prebuilt/<host>/bin/clang).
    final ndkRoot = code.targetOS == OS.android
        ? code.cCompiler?.compiler.resolve('../../../../../').toFilePath()
        : null;
    final rime = _rimeFor(
      code.targetOS,
      code.targetArchitecture,
      vendor.path,
      ndkRoot,
      code.targetOS == OS.iOS ? code.iOS.targetSdk : null,
    );
    output.dependencies.addAll(rime.dependencies);

    await FlutterRustBridgeNativeAssetsBuilder(
      cratePath: '../crates/keytao-app-bridge',
      extraCargoEnvironmentVariables: {
        ...rime.cargoEnvironment,
        // Flutter forwards CARGO_ variables to hooks through its allowlist.
        'KEYTAO_DEV_API_BASE':
            ?Platform.environment['CARGO_KEYTAO_DEV_API_BASE'],
        // Rust links for iOS 10 by default; the static Rime libraries need the
        // app's deployment target (___chkstk_darwin is missing before iOS 12).
        if (code.targetOS == OS.iOS)
          'IPHONEOS_DEPLOYMENT_TARGET':
              '${code.iOS.deploymentVersion.major}.${code.iOS.deploymentVersion.minor}',
      },
    ).run(input: input, output: output);

    for (final library in rime.bundledLibraries) {
      output.dependencies.add(Uri.file(library));
      final file = Uri.file(library).pathSegments.last;
      output.assets.code.add(
        CodeAsset(
          package: input.packageName,
          name: file.substring(0, file.indexOf('.')),
          linkMode: DynamicLoadingBundled(),
          file: await _copyForBundle(library, input),
        ),
      );
    }
  });
}

String? _releaseVersion(String path, List<Uri> dependencies) {
  final file = File(path);
  if (!file.existsSync()) return null;
  dependencies.add(file.uri);
  for (final line in file.readAsLinesSync()) {
    if (line.startsWith('version=')) {
      return line.substring('version='.length).trim();
    }
  }
  return null;
}

class _Rime {
  const _Rime(
    this.cargoEnvironment, {
    this.bundledLibraries = const [],
    this.dependencies = const [],
  });

  final Map<String, String> cargoEnvironment;
  final List<String> bundledLibraries;
  final List<Uri> dependencies;
}

_Rime _rimeFor(
  OS os,
  Architecture arch,
  String vendor,
  String? ndkRoot,
  IOSSdk? iosSdk,
) {
  final dependencies = <Uri>[];
  Map<String, String> sdk(String root) => {
    'RIME_INCLUDE_DIR': '$root/include',
    'RIME_LIB_DIR': '$root/lib',
    'BINDGEN_EXTRA_CLANG_ARGS': '-I$root/include',
    // The bridge embeds this via option_env!; the hook scrubs the caller's env.
    'OPENCC_VERSION': ?_releaseVersion(
      '$root/opencc-release.txt',
      dependencies,
    ),
  };

  switch (os) {
    case OS.macOS:
      final root = '${vendor}macos-universal';
      return _Rime(sdk(root), dependencies: dependencies);
    case OS.iOS:
      final cpu = switch (arch) {
        Architecture.arm64 => 'arm64',
        Architecture.x64 => 'x86_64',
        final other => throw UnsupportedError(
          'librime has no iOS $other build',
        ),
      };
      final root = '${vendor}ios/${iosSdk!.type}-$cpu';
      for (final path in [
        'librime-release.txt',
        'lib/librime.a',
        'lib/libchinese_ime_lm_ffi.a',
      ]) {
        final file = File('$root/$path');
        if (file.existsSync()) dependencies.add(file.uri);
      }
      final libjd = Directory.fromUri(
        Uri.directory(vendor).resolve('../../target/keytao-ios-libjd/'),
      );
      final archive = File.fromUri(libjd.uri.resolve('libjd-engine.a'));
      if (archive.existsSync()) dependencies.add(archive.uri);
      return _Rime({
        ...sdk(root),
        'KEYTAO_IOS_RIME_ROOT': root,
        if (archive.existsSync()) 'KEYTAO_IOS_LIBJD_DIR': libjd.path,
      }, dependencies: dependencies);
    case OS.android:
      final abi = switch (arch) {
        Architecture.arm64 => 'arm64-v8a',
        Architecture.arm => 'armeabi-v7a',
        Architecture.x64 => 'x86_64',
        Architecture.ia32 => 'x86',
        final other => throw UnsupportedError(
          'librime has no Android $other build',
        ),
      };
      final lib = '${vendor}android/$abi/lib';
      // Source-built librime.so needs only the shared C++ runtime bundled here.
      return _Rime(
        {
          'KEYTAO_ANDROID_RIME_ROOT': '${vendor}android',
          'ANDROID_NDK_HOME': ?ndkRoot,
          'OPENCC_VERSION': ?_releaseVersion(
            '${vendor}android/$abi/opencc-release.txt',
            dependencies,
          ),
        },
        bundledLibraries: [
          for (final name in ['librime.so', 'libc++_shared.so']) '$lib/$name',
        ],
        dependencies: dependencies,
      );
    case OS.windows:
      final windowsArch = switch (arch) {
        Architecture.x64 => 'x64',
        Architecture.arm64 => 'arm64',
        Architecture.ia32 => 'x86',
        final other => throw UnsupportedError(
          'librime has no Windows $other build',
        ),
      };
      final root = Directory.fromUri(
        Uri.directory(vendor).resolve('windows-$windowsArch'),
      );
      final libName = arch == Architecture.arm64 ? 'rime-arm64' : 'rime';
      final bin = Directory.fromUri(root.uri.resolve('bin/'));
      final libraries = <String, String>{
        for (final file in bin.listSync().whereType<File>())
          if (file.path.toLowerCase().endsWith('.dll'))
            file.uri.pathSegments.last.toLowerCase(): file.path,
      };
      if (!libraries.containsKey('$libName.dll')) {
        throw StateError('Missing $libName.dll in ${bin.path}');
      }
      // Tauri ships bin/*.dll plus the matching MSVC redistributables staged by
      // build-windows-ime.ps1. Use the arch-specific runtime, never "current",
      // which may belong to a different architecture in a multi-arch build.
      final runtime = Uri.directory(vendor)
          .resolve('../../target/keytao-windows-ime-runtime/$windowsArch/');
      for (final name in [
        'vcruntime140.dll',
        'msvcp140.dll',
        if (arch != Architecture.ia32) 'vcruntime140_1.dll',
      ]) {
        if (libraries.containsKey(name)) continue;
        final file = File.fromUri(runtime.resolve(name));
        if (!file.existsSync()) {
          throw StateError(
            'Missing $name; run scripts/build-windows-ime.ps1 -Arch $windowsArch first',
          );
        }
        libraries[name] = file.path;
      }
      return _Rime(
        {
          ...sdk(root.path),
          'KEYTAO_RIME_LIB_NAME': libName,
          'KEYTAO_RIME_DLL_NAME': '$libName.dll',
        },
        bundledLibraries: libraries.values.toList()..sort(),
        dependencies: dependencies,
      );
    case OS.linux:
      // build-linux-librime.sh installs the pinned source build at these paths.
      // container-build.sh packages librime with merged Lua in runtime/lib;
      // leave that library to the Linux packager, not CodeAssets.
      return _Rime(sdk('/usr'), dependencies: dependencies);
    default:
      return const _Rime({});
  }
}

// Always hand Flutter a private copy: installing a code asset can delete or
// rewrite the file it was given, which once removed the vendored librime.1.dylib.
Future<Uri> _copyForBundle(String library, BuildInput input) async {
  final copy = input.outputDirectory.resolve(
    Uri.file(library).pathSegments.last,
  );
  await File(library).copy(copy.toFilePath());
  return copy;
}
