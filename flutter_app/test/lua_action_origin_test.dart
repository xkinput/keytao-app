import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/app/app.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/rust/api/core.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/features/library/word_window.dart';

import 'controller_parity_test.dart' show FakeCore;

class _Origins extends FakeCore {
  final added = <String>[];
  LuaActionDto? staged;

  @override
  Future<LuaActionDto?> crateApiCoreClaimPendingLuaAction() async {
    final action = staged;
    staged = null;
    return action;
  }

  @override
  Future<UserWordComparisonDto> crateApiCoreLookupUserWord({
    required String schemeKey,
    required String word,
    required String code,
  }) async => UserWordComparisonDto(
    entry: UserWordDto(id: 0, word: word, code: code),
    status: 'none',
    words: const [],
    codes: const [],
  );

  @override
  Future<UserWordMutationDto> crateApiCoreAddUserWord({
    required String schemeKey,
    required String word,
    required String code,
    String? weight,
  }) async {
    added.add(schemeKey);
    return const UserWordMutationDto(alreadyExists: false);
  }

  @override
  Future<List<IsolatedPackageDto>> crateApiCoreIsolatedPackages() async =>
      const [
        IsolatedPackageDto(
          packageKey: 'keytao',
          displayName: 'Official',
          active: false,
          ready: true,
          schemas: [SchemaDto(id: 'keytao', name: 'KeyTao')],
        ),
        IsolatedPackageDto(
          packageKey: 'local-other',
          displayName: 'Custom',
          active: true,
          ready: true,
          schemas: [
            SchemaDto(id: 'keytao', name: 'Custom'),
            SchemaDto(id: 'custom', name: 'Unique'),
          ],
        ),
      ];
}

void main() {
  late _Origins api;
  late AppController controller;
  setUp(() {
    api = _Origins();
    RustLib.initMock(api: api);
    controller = AppController(
      info: const BridgeInfo(
        platform: BridgePlatform.macOs,
        appVersion: 'test',
        userRoot: '/isolated/keytao',
      ),
    );
  });
  tearDown(() async {
    controller.dispose();
    await api.events.close();
    RustLib.dispose();
  });

  testWidgets(
    'ozz received after switching packages saves and deploys to its source',
    (tester) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        quickAddChannel, (_) async => throw MissingPluginException());
      controller.isolatedPackages = await api.crateApiCoreIsolatedPackages();
      expect(controller.activeIsolatedPackageKey, 'local-other');
      await tester.pumpWidget(
        KeyTaoApp(
          controller: controller,
          initialOnboarding: const OnboardingDto(completed: false),
        ),
      );
      controller.handleLuaActionUrl(
        'keytao://ime/add-word?packageKey=keytao&schema=keytao&word=example&code=ex',
      );
      await tester.pump();
      await tester.pumpAndSettle();
      await tester.tap(find.text('添加并部署'));
      await tester.pumpAndSettle();
      expect(api.added, ['keytao']);
      expect(api.deployedPackages, [('keytao', 'keytao')]);
    },
  );

  testWidgets('edit and add shortcuts share the independent host and retain queued candidates', (tester) async {
    final gate = Completer<bool>();
    final opened = <Map>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(quickAddChannel, (call) async {
      expect(call.method, 'open');
      opened.add(call.arguments as Map);
      return opened.length == 1 ? await gate.future : false;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(quickAddChannel, null));
    await tester.pumpWidget(KeyTaoApp(
      controller: controller,
      initialOnboarding: const OnboardingDto(completed: false),
    ));
    for (final (path, code) in [('edit-code-order', 'aa'), ('add-word', 'ab'), ('insert-code-word', 'zz')]) {
      controller.handleLuaActionUrl('keytao://ime/$path?packageKey=keytao&schema=keytao&word=source&code=$code');
    }
    await tester.pumpAndSettle();
    expect(opened.map((request) => request['code']), ['aa']);
    gate.complete(false);
    await tester.pump();
    await tester.pumpAndSettle();
    expect(opened.map((request) => request['action']), ['edit_code_order', 'add_user_word', 'insert_code_word']);
    expect(opened.map((request) => request['code']), ['aa', 'ab', 'zz']);
    expect(opened.every((request) => request['packageKey'] == 'keytao' && request['word'] == 'source'), isTrue);
    expect(find.text('Rime 词库'), findsNothing);
  });

  test('delayed dictionary actions resolve their originating package with duplicate schema IDs', () async {
    for (final path in ['add-word', 'edit-code-order', 'insert-code-word']) {
      expect(
        controller.handleLuaActionUrl(
          'keytao://ime/$path?packageKey=keytao&schema=keytao',
        ),
        isTrue,
      );
      final action = controller.takePendingLuaAction()!;
      expect(action.packageKey, 'keytao');
      expect(await controller.resolveLuaActionPackage(action), 'keytao');
    }
    const ambiguous = LuaActionDto(action: 'add_user_word', schema: 'keytao');
    const unique = LuaActionDto(action: 'add_user_word', schema: 'custom');
    expect(await controller.resolveLuaActionPackage(ambiguous), isNull);
    expect(await controller.resolveLuaActionPackage(unique), 'local-other');
    const uninstalled = LuaActionDto(
      action: 'edit_code_order',
      packageKey: 'removed',
      schema: 'keytao',
    );
    expect(await controller.resolveLuaActionPackage(uninstalled), isNull);
  });

  test('direct mutations require a native request with a captured package, schema, word and code', () async {
    for (final action in CandidateQuickAction.values) {
      final path = action.wireName.replaceAll('_', '-');
      expect(controller.handleLuaActionUrl('keytao://ime/$path?packageKey=keytao&schema=keytao&word=w&code=c'), isFalse);
      expect(controller.hasPendingLuaAction, isFalse);
      api.staged = LuaActionDto(action: action.wireName, packageKey: 'keytao', schema: 'keytao', word: 'w', code: 'c');
      await controller.pollPendingLuaAction();
      expect(await controller.resolveLuaActionPackage(controller.takePendingLuaAction()!), 'keytao');
      final incomplete = LuaActionDto(action: action.wireName, schema: 'custom', code: 'c', word: 'w');
      expect(await controller.resolveLuaActionPackage(incomplete), isNull);
    }
  });
}
