import 'dart:async';
import 'dart:io';

import 'package:forui/forui.dart';
import 'package:material_ui/material_ui.dart';

import 'src/app/app.dart';
import 'src/app/bootstrap.dart';
import 'src/app/controller.dart';
import 'src/app/startup_snapshot.dart';
import 'src/rust/api/core.dart' as core;
import 'src/rust/api/types.dart' show BridgeInfo, UiColorSchemeDto;
import 'src/rust/frb_generated.dart';
import 'src/ui/components/components.dart' show AppButton;
import 'src/ui/features/library/dictionary_page.dart';
import 'src/ui/features/library/quick_add.dart';
import 'src/ui/features/library/word_window.dart';
import 'src/ui/theme.dart';

export 'src/app/bootstrap.dart' show hostPlatform;

Future<void> main(List<String> args) async {
  if (args.length == 1 && args.single == '--quick-add-window') {
    return quickAddMain();
  }
  WidgetsFlutterBinding.ensureInitialized();
  if (await runDesktopCommand(args) case final status?) {
    await Future.wait([stdout.flush(), stderr.flush()]);
    exit(status);
  }
  final platform = hostPlatform();
  String? snapshotPath;
  StartupSnapshot? initialSnapshot;
  try {
    snapshotPath = await resolveStartupSnapshotPath(platform)
        .timeout(const Duration(milliseconds: 50));
    final raw = await readStartupSnapshotFile(snapshotPath)
        .timeout(const Duration(milliseconds: 50));
    initialSnapshot = StartupSnapshot.tryDecode(raw);
  } catch (_) {}
  final controller = AppController(
    info: BridgeInfo(platform: platform, appVersion: appVersion, userRoot: ''),
    initializeBridge: () => initializeBridge(platform),
    initialStartupSnapshot: initialSnapshot,
    readStartupSnapshot: () async => readStartupSnapshotFile(
      snapshotPath ??= await resolveStartupSnapshotPath(platform),
    ),
    writeStartupSnapshot: (content) async => writeStartupSnapshotFile(
      snapshotPath ??= await resolveStartupSnapshotPath(platform),
      content,
    ),
    readWorkspaceStampSignature: AppController.readWorkspaceStampSignatureAsync,
    launchArgs: args,
    xdgCurrentDesktop: Platform.environment['XDG_CURRENT_DESKTOP'],
  );
  runApp(KeyTaoApp(controller: controller));
  // Paint the workspace before initializing native libraries or touching package files.
  WidgetsBinding.instance.addPostFrameCallback(
    (_) => unawaited(controller.retryStartup()),
  );
}

@pragma('vm:entry-point')
Future<void> quickAddMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  final platform = hostPlatform();
  AppController? activeController;
  void show(Widget body) {
    final home = Scaffold(resizeToAvoidBottomInset: false, body: body);
    runApp(KeyTaoTheme(
      platform: platform,
      scheme: activeController?.uiSettings?.colorScheme ?? UiColorSchemeDto.auto,
      home: home,
    ));
  }
  show(const Center(child: SizedBox(width: 180, child: FProgress())));
  try {
    final request = await quickAddChannel.invokeMapMethod<String, dynamic>(
      'takeRequest',
    );
    if (request == null) throw StateError('词条请求已失效，请在输入法中重新触发。');
    await RustLib.init();
    final controller = AppController(
      info: await core.initCore(config: await bridgeConfig(platform)),
      quickAddWindow: true,
    );
    await controller.prepareQuickAddWindow();
    activeController = controller;
    final core.LuaActionDto? action;
    if (request['pending'] == true) {
      action = await core.claimQuickAddAction();
    } else if (request['url'] case final String url) {
      final uri = Uri.parse(url);
      if (uri.scheme != 'keytao' ||
          uri.authority != 'ime' ||
          uri.pathSegments.length != 1 ||
          !AppController.wordWindowPaths.containsKey(uri.pathSegments.single) ||
          !controller.handleLuaActionUrl(url)) {
        throw StateError('无效的词条请求。');
      }
      action = controller.takePendingLuaAction();
    } else {
      action = core.LuaActionDto(
        action: request['action'] as String? ?? 'add_user_word',
        packageKey: request['packageKey'] as String?,
        schema: request['schema'] as String?,
        word: request['word'] as String?,
        code: request['code'] as String?,
      );
    }
    final quickAction = action == null ? null : CandidateQuickAction.fromWire(action.action);
    if (action == null ||
        (!AppController.wordWindowPaths.containsValue(action.action) && quickAction == null) ||
        (action.packageKey == null && action.schema == null)) {
      throw StateError('词条请求已失效，请在输入法中重新触发。');
    }
    final package = await controller.resolveLuaActionPackage(action);
    if (package == null) throw StateError('无法确认词条来源方案，请在输入法中重新触发。');
    if (action.action != 'add_user_word') {
      if (action.code?.trim().isNotEmpty != true || action.schema?.trim().isNotEmpty != true) {
        throw StateError('缺少输入方案或编码，请选中候选词后重新触发。');
      }
      show(DictionaryEditor(controller: controller, initialPackage: package,
        initialSchema: action.schema, initialCode: action.code, initialWord: action.word,
        insertAtCandidate: action.action == 'insert_code_word', quickAction: quickAction,
        shortcut: true));
      return;
    }
    show(
      quickAddForm(
        controller,
        package: package,
        schema: action.schema,
        initialWord: action.word,
        initialCode: action.code,
        standalone: true,
      ),
    );
  } catch (error) {
    show(
      Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 400),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.end,
              spacing: 16,
              children: [
                FAlert(title: const Text('无法打开词条窗口'), subtitle: SelectableText(errorText(error))),
                AppButton('关闭', onPress: () =>
                    quickAddChannel.invokeMethod<void>('close', false)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
