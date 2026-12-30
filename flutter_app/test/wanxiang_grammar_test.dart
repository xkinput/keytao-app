import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:forui/forui.dart';
import 'package:keytao/src/app/controller.dart';
import 'package:keytao/src/rust/api/core.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/app/options.dart';
import 'package:keytao/src/ui/components/components.dart';
import 'package:keytao/src/ui/features/input/choice_lines.dart';
import 'package:keytao/src/ui/features/input/input_page.dart';
import 'package:keytao/src/ui/features/input/scheme_library.dart';
import 'package:keytao/src/ui/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'scheme_menu.dart';
import 'view_fixture.dart';

class _GrammarController extends ViewController {
  _GrammarController(super.platform) {
    wanxiang = const AddonStatusDto(
      installed: true,
      deployed: true,
      version: '1',
      englishAvailable: false,
    );
    wanxiangGrammar = WanxiangGrammarStatusDto(
      available: true,
      installed: false,
      version: '',
      size: BigInt.zero,
      enabledPackages: const [],
    );
  }

  final actions = <String>[];
  final schemaModels = <(String, String), String?>{};
  final importedSchemas = <String, List<PackageSchemaDto>>{};
  final schemaRerankers = <(String, String), String?>{};
  final parameters = <(String, String, String), Map<String, int>>{};
  Completer<GrammarModelsOverviewDto>? modelDownload;

  @override
  Map<String, int> modelParametersForSchema(
    String key,
    String schemaId,
    String modelId,
  ) => parameters[(key, schemaId, modelId)] ?? const {};

  @override
  Future<bool> setSchemaModelParameters(
    String key,
    String schemaId,
    String modelId,
    Map<String, int> values,
  ) async {
    parameters[(key, schemaId, modelId)] = Map.of(values);
    notifyListeners();
    return true;
  }

  @override
  Future<List<PackageSchemaDto>> packageSchemas(
    String key, {
    bool includeModelTranslators = false,
  }) async =>
      (includeModelTranslators ? importedSchemas[key] : null) ??
      [
        PackageSchemaDto(
          id: key,
          name: key == 'keytao' ? '键道6' : key,
          selected: true,
          translators: includeModelTranslators && key == 'keytao'
              ? const ['table_translator']
              : null,
        ),
        if (key == 'keytao') ...[
          const PackageSchemaDto(
            id: 'keytao-yjl',
            name: '键道6语句流',
            selected: true,
          ),
          const PackageSchemaDto(
            id: 'keytao-dz',
            name: '键道6单字',
            selected: false,
          ),
          const PackageSchemaDto(
            id: 'easy_en',
            name: 'English',
            selected: true,
          ),
        ],
      ];

  @override
  String? rerankerModelForSchema(String key, String schemaId) =>
      schemaRerankers.containsKey((key, schemaId))
      ? schemaRerankers[(key, schemaId)]
      : super.rerankerModelForSchema(key, schemaId);

  @override
  Future<bool> setPackageReranker(
    String key,
    bool enabled, {
    String? schemaId,
    String? modelId,
  }) async {
    final id = modelId ?? AppController.rerankerModelId;
    final schema = schemaId!;
    if (enabled || rerankerModelForSchema(key, schema) == id) {
      schemaRerankers[(key, schema)] = enabled ? id : null;
    }
    actions.add('rerank:$key:$schemaId:$id:$enabled');
    notifyListeners();
    return true;
  }

  @override
  Future<bool> manageWanxiangGrammar(bool installed) async {
    actions.add('grammar:$installed');
    return true;
  }

  @override
  String? grammarModelForSchema(String key, String schemaId) =>
      schemaModels.containsKey((key, schemaId))
      ? schemaModels[(key, schemaId)]
      : super.grammarModelForSchema(key, schemaId);

  @override
  Future<bool> setSchemaGrammarModel(
    String key,
    String schemaId,
    String? modelId,
  ) async {
    if (importedSchemas.containsKey(key)) {
      if (modelId == '@default') {
        schemaModels.remove((key, schemaId));
      } else {
        schemaModels[(key, schemaId)] = modelId ?? '@off';
      }
    } else {
      schemaModels[(key, schemaId)] = modelId;
    }
    actions.add('schema-model:$key:$schemaId:${modelId ?? 'off'}');
    notifyListeners();
    return true;
  }

  @override
  Future<bool> manageGrammarModel(String modelId, bool installed) async {
    if (modelId == AppController.wanxiangHansModelId) {
      return manageWanxiangGrammar(installed);
    }
    actions.add('model:$modelId:$installed');
    final download = modelDownload;
    if (installed && download != null) {
      busy = true;
      operation = OperationKind.wanxiangGrammar;
      managingGrammarModelId = modelId;
      notifyListeners();
      try {
        grammarModels = await download.future;
      } finally {
        busy = false;
        operation = null;
        managingGrammarModelId = null;
        notifyListeners();
      }
    }
    return true;
  }

  @override
  Future<void> cancelWanxiangGrammarDownload() async {
    actions.add('cancel');
  }

  @override
  Future<void> cancelDownload() async {
    actions.add('cancel-scheme-download');
  }
}

Future<void> _pump(WidgetTester tester, _GrammarController controller) async {
  await tester.pumpWidget(
    KeyTaoTheme(
      key: ValueKey(controller.info.platform),
      platform: controller.info.platform,
      home: FScaffold(
        child: SingleChildScrollView(
          child: SchemeLibrarySections(controller: controller),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  const rowKey = ValueKey('wanxiang-grammar');
  const rerankerParameters = [
    GrammarModelParameterDto(
      key: 'max_sentences',
      label: '重排范围',
      description: '比较多个整句候选。',
      min: 1,
      max: 9,
      defaultValue: 9,
    ),
    GrammarModelParameterDto(
      key: 'sentence_cutoff_percent',
      label: '候选分差',
      description: '相邻备选句的分差。',
      min: 0,
      max: 100,
      defaultValue: 10,
    ),
  ];
  GrammarModelItemDto reranker(String size, {bool installed = true}) =>
      GrammarModelItemDto(
        id: 'metasequoia-${size.toLowerCase()}',
        name: '水杉候选重排 $size',
        shortName: '水杉 $size',
        description: '适合全拼、双拼整句。',
        repoUrl: '',
        installed: installed,
        version: 'model-v1',
        size: BigInt.one,
        parameters: rerankerParameters,
      );
  Finder rerankerChoice(String id) =>
      find.byKey(ValueKey('schema-reranker-$id'));
  AppSlider slider(WidgetTester tester, String key) => tester.widget(
    find.descendant(
      of: find.byKey(ValueKey('model-parameter-$key')),
      matching: find.byType(AppSlider),
    ),
  );

  testWidgets(
    'the iOS reranker has its own shelf and per-scheme choices without Octagram',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(375, 812);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final c = _GrammarController(BridgePlatform.ios)
        ..grammarModels = GrammarModelsOverviewDto(
          available: false,
          models: [reranker('4M'), reranker('25M', installed: false)],
          packageModels: const {},
          rerankerPackages: const ['wanxiang'],
          rerankerSchemas: const {
            'wanxiang': ['wanxiang'],
          },
        );
      addTearDown(c.dispose);
      await _pump(tester, c);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('shelf-model-metasequoia-25m')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('shelf-model-wanxiang-lts-zh-hans')),
        findsNothing,
      );
      for (final (id, action, install) in [
        ('metasequoia-25m', '下载', true),
        ('metasequoia-4m', '卸载', false),
      ]) {
        if (id == 'metasequoia-4m') {
          final title = find.byKey(
            const ValueKey('model-variant-title-metasequoia-25m'),
          );
          await tester.ensureVisible(title);
          await tester.tap(title);
          await tester.pumpAndSettle();
          await tapMenuLine(tester, '水杉·4M');
        }
        final card = find.byKey(ValueKey('shelf-model-$id'));
        final button = find.descendant(
          of: card,
          matching: find.widgetWithText(AppButton, action),
        );
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pumpAndSettle();
        if (!install) {
          expect(c.actions, hasLength(1));
          await answer(tester, action);
        }
        expect(c.actions.last, 'model:$id:$install');
      }
      await openSchemeMenu(tester, 'wanxiang');
      await tapMenuLine(tester, '语法模型');
      final option = rerankerChoice('metasequoia-4m');
      expect(
        tester.widget<RadioLine>(rerankerChoice('metasequoia-25m')).onPress,
        isNull,
      );
      const largeModel = 'metasequoia-25m';
      final download = find.byKey(const ValueKey('model-download-$largeModel'));
      final largeParameters = find.byKey(
        const ValueKey('model-parameters-$largeModel'),
      );
      expect(largeParameters, findsNothing);
      c.modelDownload = Completer<GrammarModelsOverviewDto>();
      await tester.ensureVisible(download);
      await tester.tap(download);
      await tester.pump();
      expect(c.actions.last, 'model:$largeModel:true');
      expect(tester.widget<AppButton>(download).busy, true);
      c.modelDownload!.complete(
        GrammarModelsOverviewDto(
          available: false,
          models: [reranker('4M'), reranker('25M')],
          packageModels: const {},
          rerankerSchemas: const {
            'wanxiang': ['wanxiang'],
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(download, findsNothing);
      expect(largeParameters, findsOneWidget);
      expect(tester.widget<RadioLine>(option).selected, true);
      final off = rerankerChoice('off');
      await tester.ensureVisible(off);
      await tester.tap(off);
      await tester.pumpAndSettle();
      expect(c.actions.last, 'rerank:wanxiang:wanxiang:metasequoia-4m:false');

      final parameters = find.byKey(
        const ValueKey('model-parameters-metasequoia-4m'),
      );
      expect(
        tester.getRect(option).contains(tester.getCenter(parameters)),
        true,
      );
      final range = find.byKey(const ValueKey('model-parameter-max_sentences'));
      Future<void> openParameters() async {
        await tester.ensureVisible(parameters);
        await tester.tap(parameters);
        await tester.pumpAndSettle();
      }

      await openParameters();
      expect(slider(tester, 'max_sentences').value, 9);
      expect(find.textContaining('仅在方案使用脚本翻译器时生效'), findsNWidgets(2));
      await tester.tap(
        find.descendant(of: range, matching: find.byType(Slider)),
      );
      await tester.pumpAndSettle();
      final changed = slider(tester, 'max_sentences').value.toInt();
      expect(changed, inInclusiveRange(2, 8));
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      final target = ('wanxiang', 'wanxiang', AppController.rerankerModelId);
      expect(c.parameters[target], {'max_sentences': changed});
      expect(c.rerankerModelForSchema('wanxiang', 'wanxiang'), isNull);

      await openParameters();
      expect(slider(tester, 'max_sentences').value, changed);
      await tester.tap(find.text('恢复默认'));
      await tester.pumpAndSettle();
      expect(slider(tester, 'max_sentences').value, 9);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(c.parameters[target], {'max_sentences': changed});

      await openParameters();
      await tester.tap(find.text('恢复默认'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(c.parameters[target], isEmpty);
    },
  );

  testWidgets('switching reranker weights preserves the schema grammar model', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 1200);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    const small = 'metasequoia-4m';
    const large = 'metasequoia-25m';
    const gram = 'zh-hans-t-essay-bgw';
    final c = _GrammarController(BridgePlatform.macOs)
      ..grammarModels = GrammarModelsOverviewDto(
        available: true,
        packageModels: const {},
        schemaModels: const {
          'wanxiang': {'wanxiang': gram},
        },
        rerankerSchemas: const {
          'wanxiang': ['wanxiang'],
        },
        rerankerModels: const {
          'wanxiang': {'wanxiang': large},
        },
        models: [
          reranker('4M'),
          reranker('25M'),
          GrammarModelItemDto(
            id: gram,
            name: '八股文·简体',
            shortName: '八股文·简体',
            description: '',
            repoUrl: '',
            installed: true,
            version: '',
            size: BigInt.one,
          ),
        ],
      );
    addTearDown(c.dispose);
    c.parameters[('wanxiang', 'wanxiang', large)] = {'max_sentences': 3};
    await _pump(tester, c);
    await openSchemeMenu(tester, 'wanxiang');
    await tapMenuLine(tester, '语法模型');

    final gramOption = find.byKey(
      const ValueKey('grammar-model-option-wanxiang-$gram'),
    );
    void expectSelection(String? id) {
      for (final choice in [small, large, 'off']) {
        expect(
          tester.widget<RadioLine>(rerankerChoice(choice)).selected,
          choice == (id ?? 'off'),
        );
      }
      expect(tester.widget<RadioLine>(gramOption).selected, true);
    }

    expectSelection(large);
    final parameters = find.byKey(const ValueKey('model-parameters-$large'));
    await tester.ensureVisible(parameters);
    await tester.tap(parameters);
    await tester.pumpAndSettle();
    expect(find.text('水杉 25M参数'), findsOneWidget);
    expect(slider(tester, 'max_sentences').value, 3);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    for (final (pressed, model, enabled) in [
      (small, small, true),
      (large, large, true),
      ('off', large, false),
    ]) {
      final choice = rerankerChoice(pressed);
      await tester.ensureVisible(choice);
      await tester.tap(choice);
      await tester.pumpAndSettle();
      expect(c.actions.last, 'rerank:wanxiang:wanxiang:$model:$enabled');
      expectSelection(enabled ? model : null);
    }
  });

  testWidgets('grammar size and action fit a narrow macOS card', (
    tester,
  ) async {
    final c = _GrammarController(BridgePlatform.macOs);
    addTearDown(c.dispose);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(220, 1200);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    for (final installed in [false, true]) {
      c.wanxiangGrammar = WanxiangGrammarStatusDto(
        available: true,
        installed: installed,
        version: '',
        size: BigInt.from(426770496),
        enabledPackages: const [],
      );
      await _pump(tester, c);
      final row = find.byKey(rowKey);
      final size = find.descendant(
        of: row,
        matching: find.text(c.wanxiangGrammarSize),
      );
      final action = find.descendant(
        of: row,
        matching: find.widgetWithText(AppButton, installed ? '卸载' : '下载'),
      );
      expect(size, findsOneWidget);
      expect(action, findsOneWidget);
      expect(
        tester.getRect(size).intersect(tester.getRect(row)),
        tester.getRect(size),
      );
      expect(
        tester.getRect(action).intersect(tester.getRect(row)),
        tester.getRect(action),
      );
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(action);
      await tester.tap(action);
      await tester.pumpAndSettle();
      if (installed) await answer(tester, '卸载');
      expect(c.actions.last, 'grammar:${!installed}');
    }
  });

  testWidgets('models section shows Wanxiang on every platform with Octagram', (
    tester,
  ) async {
    for (final platform in BridgePlatform.values) {
      final c = _GrammarController(platform);
      addTearDown(c.dispose);
      await _pump(tester, c);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('addon-models')),
          matching: find.byKey(rowKey),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: schemeCard('wanxiang'),
          matching: find.byKey(rowKey),
        ),
        findsNothing,
      );
      c.wanxiangGrammar = WanxiangGrammarStatusDto(
        available: false,
        installed: false,
        version: '',
        size: BigInt.zero,
        enabledPackages: const [],
      );
      await _pump(tester, c);
      expect(find.byKey(rowKey), findsNothing);
    }
    // The default variants remain visible without Wanxiang Pinyin installed.
    final c = _GrammarController(BridgePlatform.macOs)..wanxiang = null;
    addTearDown(c.dispose);
    await _pump(tester, c);
    expect(find.byKey(rowKey), findsOneWidget);
    expect(
      find.byKey(const ValueKey('grammar-model-wanxiang-lts-zh-hant')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('grammar-model-zh-hans-t-essay-bgw')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('grammar-model-zh-hant-t-essay-bgw')),
      findsNothing,
    );
    final title = find.byKey(
      const ValueKey('model-variant-title-wanxiang-lts-zh-hans'),
    );
    await tester.ensureVisible(title);
    await tester.tap(title);
    await tester.pumpAndSettle();
    await tapMenuLine(tester, '万象·繁体');
    expect(
      find.byKey(const ValueKey('grammar-model-wanxiang-lts-zh-hant')),
      findsOneWidget,
    );
  });

  testWidgets('grammar row downloads, deletes and only cancels the download', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(900, 1200);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final c = _GrammarController(BridgePlatform.macOs);
    addTearDown(c.dispose);
    final row = find.byKey(rowKey);
    Finder action(String text) =>
        find.descendant(of: row, matching: find.text(text));
    await _pump(tester, c);
    expect(action(formatLogBytes(BigInt.from(390786092))), findsOneWidget);
    await tester.tap(action('下载'));
    expect(c.actions, ['grammar:true']);

    c.wanxiangGrammar = WanxiangGrammarStatusDto(
      available: true,
      installed: true,
      version: 'LTS',
      size: BigInt.from(1024),
      enabledPackages: const [],
    );
    await _pump(tester, c);
    expect(action('1.0 KB'), findsOneWidget);
    await tester.tap(action('卸载'));
    await tester.pumpAndSettle();
    expect(c.actions, ['grammar:true']);
    await answer(tester, '卸载');
    expect(c.actions.last, 'grammar:false');

    final idleHeight = tester.getSize(row).height;
    c.busy = true;
    c.operation = OperationKind.wanxiangGrammar;
    for (final stage in [
      'wanxiang-grammar-download',
      'wanxiang-grammar-deploy',
    ]) {
      c.wanxiangGrammarProgress = InstallProgressDto(
        stage: stage,
        percent: 40,
        message: '40%',
      );
      await _pump(tester, c);
      final downloading = stage == 'wanxiang-grammar-download';
      final bar = find.descendant(of: row, matching: find.byType(AppProgress));
      expect(bar, downloading ? findsOneWidget : findsNothing);
      if (downloading) expect(tester.widget<AppProgress>(bar).value, .4);
      final button = tester.widget<AppButton>(
        find.descendant(of: row, matching: find.byType(AppButton)),
      );
      expect(button.label, downloading ? '取消' : '部署中… 40%');
      expect(button.busy, !downloading);
      expect(button.onPress != null, downloading);
      // The progress never increases the card height.
      expect(tester.getSize(row).height, idleHeight);
      if (downloading) await tester.tap(find.byWidget(button));
    }
    expect(c.actions.last, 'cancel');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'editing models targets one selected schema without switching the input method',
    (tester) async {
      final c = _GrammarController(BridgePlatform.macOs)
        ..currentSchemaId = 'keytao-yjl'
        ..wanxiangGrammar = WanxiangGrammarStatusDto(
          available: true,
          installed: true,
          version: 'LTS',
          size: BigInt.from(1024),
          enabledPackages: const ['keytao'],
        )
        ..installedPackages = [
          const InstalledPackageDto(
            schemeKey: 'keytao',
            version: '1.0.0',
            active: true,
            inUse: true,
            hasPackageZip: true,
            supportsUserWords: true,
            engine: 'rime',
          ),
          const InstalledPackageDto(
            schemeKey: 'local-demo',
            version: '1.0.0',
            active: false,
            inUse: false,
            hasPackageZip: true,
            supportsUserWords: true,
            displayName: '本地演示',
            engine: 'rime',
          ),
        ];
      addTearDown(c.dispose);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 1200);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      Future<void> pumpSchemes() async {
        await tester.pumpWidget(
          KeyTaoTheme(
            platform: c.info.platform,
            home: FScaffold(
              child: SingleChildScrollView(
                child: Column(
                  children: [
                    SchemePackageRow(controller: c, schemeKey: 'keytao'),
                    SchemePackageRow(controller: c, schemeKey: 'local-demo'),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await pumpSchemes();

      c.schemaModels[('keytao', 'keytao-yjl')] =
          AppController.wanxiangHansModelId;
      c.grammarModels = GrammarModelsOverviewDto(
        available: true,
        packageModels: const {},
        models: [
          GrammarModelItemDto(
            id: AppController.wanxiangHansModelId,
            name: '万象语法模型（简体）',
            shortName: '万象简体',
            description: '根据上下文改善中文整句候选。',
            repoUrl: '',
            installed: true,
            version: 'LTS',
            size: BigInt.one,
            parameters: const [
              GrammarModelParameterDto(
                key: 'contextual_suggestions',
                label: '上文联想',
                description: '参考已经输入的文字。',
                min: 0,
                max: 1,
                defaultValue: 1,
              ),
              GrammarModelParameterDto(
                key: 'max_homophones',
                label: '同音上限',
                description: '',
                min: 1,
                max: 32,
                defaultValue: 8,
              ),
              GrammarModelParameterDto(
                key: 'max_homographs',
                label: '同码上限',
                description: '',
                min: 1,
                max: 32,
                defaultValue: 7,
              ),
            ],
          ),
          GrammarModelItemDto(
            id: AppController.rerankerModelId,
            name: '水杉候选重排',
            shortName: '水杉',
            description: '使用本地模型调整整句首选。',
            repoUrl: '',
            installed: true,
            version: '1',
            size: BigInt.one,
            parameters: rerankerParameters,
          ),
          GrammarModelItemDto(
            id: 'zh-hans-t-essay-bgw',
            name: '八股文·简体',
            shortName: '八股文·简体',
            description: '',
            repoUrl: '',
            installed: false,
            version: '',
            size: BigInt.one,
            parameters: const [
              GrammarModelParameterDto(
                key: 'collocation_min_length',
                label: '强搭配最短长度',
                description: '匹配长度。',
                min: 2,
                max: 9,
                defaultValue: 2,
              ),
            ],
          ),
        ],
      );
      await openSchemeMenu(tester, 'keytao');
      await tapMenuLine(tester, '语法模型');
      expect(find.text('键道6语句流　keytao-yjl'), findsOneWidget);
      expect(tester.widget<DialogPane>(find.byType(DialogPane)).title, '语法模型');
      expect(
        find.byKey(const ValueKey('model-parameters-zh-hans-t-essay-bgw')),
        findsNothing,
      );
      final download = find.byKey(
        const ValueKey('model-download-zh-hans-t-essay-bgw'),
      );
      await tester.ensureVisible(download);
      await tester.tap(download);
      await tester.pumpAndSettle();
      expect(c.actions, ['model:zh-hans-t-essay-bgw:true']);
      final reranker = rerankerChoice('metasequoia-4m');
      await tester.ensureVisible(reranker);
      await tester.tap(reranker);
      await tester.pumpAndSettle();
      expect(c.actions.last, 'rerank:keytao:keytao-yjl:metasequoia-4m:true');
      final off = find.byKey(const ValueKey('grammar-model-option-keytao-off'));
      await tester.ensureVisible(off);
      await tester.tap(off);
      await tester.pumpAndSettle();
      expect(c.actions.last, 'schema-model:keytao:keytao-yjl:off');
      await tester.tap(find.byKey(const ValueKey('model-schema-selector')));
      await tester.pumpAndSettle();
      expect(menuLine('键道6语句流　keytao-yjl'), findsOneWidget);
      expect(find.textContaining('keytao-dz'), findsNothing);
      expect(find.textContaining('easy_en'), findsNothing);
      await tapMenuLine(tester, '键道6　keytao');
      expect(tester.widget<RadioLine>(reranker).selected, false);
      await tester.tap(
        find.byKey(const ValueKey('model-parameters-metasequoia-4m')),
      );
      await tester.pumpAndSettle();
      for (final key in ['max_sentences', 'sentence_cutoff_percent']) {
        expect(slider(tester, key).onChanged, isNull);
      }
      expect(find.textContaining('当前方案未使用脚本翻译器，此项不可调'), findsNWidgets(2));
      expect(find.text('保存'), findsNothing);
      await tester.tap(find.text('关闭').last);
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(
          const ValueKey('grammar-model-option-keytao-wanxiang-lts-zh-hans'),
        ),
      );
      await tester.pumpAndSettle();
      expect(c.actions.last, 'schema-model:keytao:keytao:wanxiang-lts-zh-hans');
      await tester.tap(
        find.byKey(const ValueKey('model-parameters-wanxiang-lts-zh-hans')),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('输入方案 · 键道6\n'), findsOneWidget);
      for (final (key, supported) in [
        ('max_homophones', false),
        ('max_homographs', true),
      ]) {
        expect(slider(tester, key).onChanged != null, supported);
      }
      await tester.tap(
        find.byWidgetPredicate(
          (widget) => widget is AppSwitch && widget.label == '上文联想',
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(c.parameters, {
        ('keytao', 'keytao', AppController.wanxiangHansModelId): {
          'contextual_suggestions': 0,
        },
      });
      expect(c.grammarModelForSchema('keytao', 'keytao-yjl'), isNull);
      expect(
        c.rerankerModelForSchema('keytao', 'keytao-yjl'),
        'metasequoia-4m',
      );
      expect(c.currentSchemaId, 'keytao-yjl');
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();

      // Single-schema packages still identify the schema being edited.
      await openSchemeMenu(tester, 'local-demo');
      await tapMenuLine(tester, '语法模型');
      expect(find.byKey(const ValueKey('model-schema-selector')), findsNothing);
      expect(find.text('local-demo'), findsOneWidget);
      await tester.tap(
        find.byKey(
          const ValueKey(
            'grammar-model-option-local-demo-wanxiang-lts-zh-hans',
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        c.actions.last,
        'schema-model:local-demo:local-demo:wanxiang-lts-zh-hans',
      );
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();

      // In Libjd mode, the switch is hidden.
      c.inputEngine = 'libjd_engine';
      await pumpSchemes();
      await openSchemeMenu(tester, 'keytao');
      expect(menuLine('仓库地址'), findsOneWidget);
      expect(menuLine('语法模型'), findsNothing);
    },
  );

  testWidgets('imported grammar defaults and overrides are per schema', (
    tester,
  ) async {
    const key = 'local-dual';
    const shared = AppController.wanxiangHansModelId;
    final files = {
      'models/word.gram': BigInt.from(2097152),
      'other/word.gram': BigInt.from(1024),
    };
    final c = _GrammarController(BridgePlatform.macOs)
      ..installedPackages = const [
        InstalledPackageDto(
          schemeKey: key,
          displayName: '双方案',
          source: 'local',
          active: false,
          hasPackageZip: true,
        ),
      ]
      ..grammarModels = GrammarModelsOverviewDto(
        available: true,
        packageModels: const {},
        models: [
          GrammarModelItemDto(
            id: shared,
            name: '万象',
            shortName: '万象',
            description: '',
            repoUrl: '',
            installed: true,
            version: 'LTS',
            size: BigInt.one,
          ),
        ],
      );
    c.importedSchemas[key] = [
      PackageSchemaDto(
        id: 'a',
        name: '主方案',
        selected: true,
        defaultGrammarLanguage: 'models/word',
        bundledModelFiles: files,
      ),
      PackageSchemaDto(
        id: 'b',
        name: '副方案',
        selected: true,
        bundledModelFiles: files,
      ),
      PackageSchemaDto(
        id: 'c',
        name: '缺文件方案',
        selected: true,
        defaultGrammarLanguage: 'missing/word',
        bundledModelFiles: files,
      ),
    ];
    addTearDown(c.dispose);
    Finder lookup(String id) => find.byKey(ValueKey(id));
    Future<void> press(String id) async {
      final target = lookup(id);
      await tester.ensureVisible(target);
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    Future<void> selectSchema(String label) async {
      await press('model-schema-selector');
      await tapMenuLine(tester, label);
    }

    bool checked(String id) => tester
        .widget<RadioLine>(lookup('grammar-model-option-$key-$id'))
        .selected;
    await _pump(tester, c);
    await tester.pumpAndSettle();
    await press('model-shelf-settings');
    await tapMenuLine(tester, '双方案');
    expect(
      find.text(
        '默认引用 · models/word.gram · ${formatLogBytes(files['models/word.gram']!)}',
      ),
      findsOneWidget,
    );
    expect(checked('default'), true);
    expect(checked('off'), false);
    await tester.tap(find.text('随包但此方案未引用的模型（1）'));
    await tester.pumpAndSettle();
    expect(
      find.text(
        'other/word.gram · ${formatLogBytes(files['other/word.gram']!)}',
      ),
      findsOneWidget,
    );
    await press('grammar-model-option-$key-off');
    expect(c.schemaModels[(key, 'a')], '@off');
    expect(checked('off'), true);
    await selectSchema('副方案　b');
    expect(find.text('默认关闭 · 此输入方案未引用语法模型'), findsOneWidget);
    expect(find.text('随包但此方案未引用的模型（2）'), findsOneWidget);
    expect(checked('default'), true);
    await press('grammar-model-option-$key-$shared');
    expect(checked(shared), true);
    await selectSchema('缺文件方案　c');
    expect(find.text('缺少模型文件 · missing/word.gram'), findsOneWidget);
    expect(checked('default'), true);
    await selectSchema('主方案　a');
    expect(checked('off'), true);
    await press('grammar-model-option-$key-default');
    expect(checked('default'), true);
    expect(checked('off'), false);
    expect(c.actions.last, 'schema-model:$key:a:@default');
    expect(c.schemaModels, {(key, 'b'): shared});
  });

  testWidgets('a scheme without a model file can go back to its default', (
    tester,
  ) async {
    const key = 'local-plain';
    const shared = AppController.wanxiangHansModelId;
    final c = _GrammarController(BridgePlatform.macOs)
      ..installedPackages = const [
        InstalledPackageDto(
          schemeKey: key,
          displayName: '无模型方案',
          source: 'local',
          active: false,
          hasPackageZip: true,
        ),
      ]
      ..grammarModels = GrammarModelsOverviewDto(
        available: true,
        packageModels: const {},
        models: [
          GrammarModelItemDto(
            id: shared,
            name: '万象',
            shortName: '万象',
            description: '',
            repoUrl: '',
            installed: true,
            version: 'LTS',
            size: BigInt.one,
          ),
        ],
      );
    addTearDown(c.dispose);
    c.importedSchemas[key] = const [
      PackageSchemaDto(
        id: 'a',
        name: '主方案',
        selected: true,
        bundledModelFiles: {},
      ),
    ];
    await _pump(tester, c);
    await tester.pumpAndSettle();
    await showAllSchemes(tester);
    await openSchemeMenu(tester, key);
    await tapMenuLine(tester, '语法模型');
    Finder option(String id) =>
        find.byKey(ValueKey('grammar-model-option-$key-$id'));
    bool checked(String id) => tester.widget<RadioLine>(option(id)).selected;
    expect(option('default'), findsOneWidget);
    expect(checked('default'), isTrue);
    expect(checked('off'), isFalse);
    for (final id in [shared, 'default']) {
      await tester.ensureVisible(option(id));
      await tester.tap(option(id));
      await tester.pumpAndSettle();
      expect(checked(id), isTrue);
    }
    expect(c.actions.last, 'schema-model:$key:a:@default');
  });

  testWidgets(
    'imported grammar files remain visible on iOS without model plugins',
    (tester) async {
      const key = 'local-offline';
      final size = BigInt.from(4096);
      final c = _GrammarController(BridgePlatform.ios)
        ..grammarModels = const GrammarModelsOverviewDto(
          available: false,
          models: [],
          packageModels: {},
        )
        ..installedPackages = const [
          InstalledPackageDto(
            schemeKey: key,
            active: false,
            hasPackageZip: true,
            source: 'local',
            displayName: '离线方案',
          ),
        ];
      addTearDown(c.dispose);
      c.importedSchemas[key] = [
        for (final language in ['dict/model', 'missing/model'])
          PackageSchemaDto(
            id: language.split('/').first,
            name: language,
            selected: true,
            defaultGrammarLanguage: language,
            bundledModelFiles: {
              'other/model.gram': size,
              'dict/model.gram': size,
            },
          ),
      ];
      await _pump(tester, c);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('addon-models')), findsNothing);
      await showAllSchemes(tester);
      await openSchemeMenu(tester, key);
      await tapMenuLine(tester, '语法模型');
      expect(
        find.textContaining('默认引用 · dict/model.gram · ${formatLogBytes(size)}'),
        findsOneWidget,
      );
      expect(find.textContaining('当前平台未加载语法模型插件'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('model-schema-selector')));
      await tester.pumpAndSettle();
      await tapMenuLine(tester, 'missing/model　missing');
      expect(
        find.textContaining('缺少模型文件 · missing/model.gram'),
        findsOneWidget,
      );
      await tester.tap(find.text('随包但此方案未引用的模型（2）'));
      await tester.pumpAndSettle();
      expect(
        tester
            .getTopLeft(find.text('dict/model.gram · ${formatLogBytes(size)}'))
            .dy,
        lessThan(
          tester
              .getTopLeft(
                find.text('other/model.gram · ${formatLogBytes(size)}'),
              )
              .dy,
        ),
      );
      expect(
        find.byKey(const ValueKey('grammar-model-option-$key-off')),
        findsNothing,
      );
      expect(rerankerChoice('metasequoia-4m'), findsNothing);
      expect(rerankerChoice('metasequoia-25m'), findsNothing);
      expect(
        find.descendant(of: find.byType(DialogPane), matching: find.text('下载')),
        findsNothing,
      );
      expect(c.actions, isEmpty);
    },
  );

  testWidgets('installed add-on schemes control their own grammar model', (
    tester,
  ) async {
    const model = 'zh-hans-t-essay-bgw';
    final c = _GrammarController(BridgePlatform.macOs)
      ..grammarModels = GrammarModelsOverviewDto(
        available: true,
        models: [
          GrammarModelItemDto(
            id: model,
            name: 'BGW',
            shortName: 'BGW',
            description: '',
            repoUrl: '',
            installed: true,
            version: '1',
            size: BigInt.one,
          ),
        ],
        packageModels: const {'rime_mint': model},
      );
    for (final slot in c.rimeAddons.values) {
      slot.status = c.wanxiang;
    }
    c.schemaModels[('rime_mint', 'rime_mint')] = model;
    addTearDown(c.dispose);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 1000);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      KeyTaoTheme(
        platform: c.info.platform,
        home: FScaffold(child: InputPage(controller: c)),
      ),
    );
    await tester.pumpAndSettle();

    for (final key in [
      'wanxiang',
      'rime_mint',
      'rime_frost',
      'triple_pinyin_lssp',
    ]) {
      await openSchemeMenu(tester, key);
      await tapMenuLine(tester, '语法模型');
      final prefix = 'grammar-model-option-$key';
      final off = find.byKey(ValueKey('$prefix-off'));
      final option = find.byKey(ValueKey('$prefix-$model'));
      final enabled = key == 'rime_mint';
      expect(tester.widget<RadioLine>(option).selected, enabled);
      expect(tester.widget<RadioLine>(off).selected, !enabled);
      await tester.tap(enabled ? off : option);
      await tester.pumpAndSettle();
      expect(
        c.actions.last,
        'schema-model:$key:$key:${enabled ? 'off' : model}',
      );
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();
    }
  });

  testWidgets('model shelf reports the live catalogue size', (tester) async {
    final c = _GrammarController(BridgePlatform.macOs)
      ..grammarModels = GrammarModelsOverviewDto(
        available: true,
        models: [
          GrammarModelItemDto(
            id: AppController.wanxiangHansModelId,
            name: 'Test model',
            shortName: 'Test',
            description: 'Test description',
            repoUrl: '',
            installed: false,
            version: '',
            size: BigInt.from(1048576),
          ),
          GrammarModelItemDto(
            id: AppController.rerankerModelId,
            name: 'Reranker',
            shortName: 'Reranker',
            description:
                'This model uses context to rank complete suggestions. '
                'It preserves the order of exact dictionary matches and can run '
                'alongside sentence composition.',
            repoUrl: '',
            installed: true,
            version: '1',
            size: BigInt.one,
          ),
        ],
        packageModels: const {},
      );
    addTearDown(c.dispose);
    await _pump(tester, c);
    final model = find.byKey(rowKey);
    final reranker = find.byKey(
      const ValueKey('grammar-model-${AppController.rerankerModelId}'),
    );
    expect(
      find.descendant(
        of: model,
        matching: find.text(formatLogBytes(BigInt.from(1048576))),
      ),
      findsOneWidget,
    );
    final download = find.descendant(
      of: model,
      matching: find.widgetWithText(AppButton, AppStrings.download),
    );
    expect(
      find.descendant(
        of: reranker,
        matching: find.widgetWithText(AppButton, AppStrings.uninstall),
      ),
      findsOneWidget,
    );
    await tester.ensureVisible(download);
    await tester.tap(download);
    await tester.pumpAndSettle();
    expect(c.actions, ['grammar:true']);
  });

  testWidgets(
    'downloading a cloud scheme keeps card height unchanged and can be cancelled',
    (tester) async {
      final c = _GrammarController(BridgePlatform.macOs);
      addTearDown(c.dispose);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(900, 1200);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      Future<void> pumpCard() async {
        await tester.pumpWidget(
          KeyTaoTheme(
            platform: c.info.platform,
            home: FScaffold(
              child: Center(
                child: SizedBox(
                  width: 300,
                  child: SchemePackageRow(controller: c, schemeKey: 'keydo'),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await pumpCard();
      final card = find.byKey(const ValueKey('scheme-package-keydo'));
      final idleHeight = tester.getSize(card).height;

      c
        ..busy = true
        ..operation = OperationKind.install
        ..installingSchemeKey = 'keydo'
        ..installProgress = const InstallProgressDto(
          stage: 'downloading',
          percent: 35,
          message: '正在下载…',
        );
      await pumpCard();

      expect(tester.getSize(card).height, closeTo(idleHeight, 1.0));
      expect(
        tester
            .widget<AppProgress>(
              find.descendant(of: card, matching: find.byType(AppProgress)),
            )
            .value,
        .35,
      );
      await tester.tap(schemeButton('keydo', '取消'));
      await tester.pumpAndSettle();
      expect(c.actions.last, 'cancel-scheme-download');
    },
  );

  testWidgets(
    'damaged grammar model shows damaged badge and supports delete or re-download',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(900, 1200);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final c = _GrammarController(BridgePlatform.macOs)
        ..grammarModels = GrammarModelsOverviewDto(
          available: true,
          packageModels: const {},
          models: [
            GrammarModelItemDto(
              id: AppController.wanxiangHansModelId,
              name: '万象语法模型（简体）',
              shortName: '万象·简体',
              description: '简体大语料模型。',
              repoUrl: 'https://github.com/amzxyz/rime-wanxiang-data',
              installed: false,
              damaged: true,
              version: '',
              size: BigInt.from(390786092),
            ),
          ],
        );
      addTearDown(c.dispose);
      await _pump(tester, c);
      await tester.pumpAndSettle();

      final card = find.byKey(rowKey);
      expect(
        find.descendant(of: card, matching: find.text('文件已损坏')),
        findsOneWidget,
      );
      final redownload = find.descendant(
        of: card,
        matching: find.widgetWithText(AppButton, '下载'),
      );
      expect(redownload, findsOneWidget);
      await tester.tap(redownload);
      await tester.pumpAndSettle();
      expect(c.actions.last, 'grammar:true');

      final deleteBtn = find.byKey(
        const ValueKey('delete-damaged-model-wanxiang-lts-zh-hans'),
      );
      expect(deleteBtn, findsOneWidget);
      await tester.tap(deleteBtn);
      await tester.pumpAndSettle();
      await answer(tester, '卸载');
      expect(c.actions.last, 'grammar:false');
    },
  );
}
