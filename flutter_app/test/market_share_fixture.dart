import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keytao/src/rust/api/market.dart';
import 'package:keytao/src/rust/api/types.dart';
import 'package:keytao/src/rust/frb_generated.dart';
import 'package:keytao/src/ui/shell_frame.dart';
import 'package:keytao/src/ui/theme.dart';

import 'screenshots/shots.dart';
import 'skin_fixture.dart';

/// Recorded `marketShare` request.
class ShareRequest {
  const ShareRequest({
    required this.kind,
    required this.localId,
    required this.name,
    required this.description,
  });

  final MarketKindDto kind;
  final String localId;
  final String name;
  final String description;
}

/// Recorded `marketUpdate` request.
class UpdateRequest {
  const UpdateRequest({
    required this.id,
    this.name,
    this.description,
  });

  final String id;
  final String? name;
  final String? description;
}

/// In-memory Rust core mock for market share and "我的分享" tests.
class MarketShareCore extends SkinCore {
  MarketShareCore({bool withOwnItems = true, bool signedIn = true}) {
    current = 'keytao.standard';
    if (signedIn) {
      account = const AccountUserDto(
        id: 7,
        nickname: '键友',
        email: 'user@example.invalid',
      );
    }
    if (withOwnItems) {
      _addPrototypeOwnThemes();
    }
  }

  AccountUserDto? account;
  final ownPictureThemeIds = <String>{};
  final customKeyboardLayouts = <String, String>{};
  final customKeyboardNames = <String, String>{};

  final previewRequests = <(MarketKindDto, String)>[];
  final shareRequests = <ShareRequest>[];
  final updateRequests = <UpdateRequest>[];
  final withdrawRequests = <String>[];
  int mineCalls = 0;

  Object? previewError;
  Object? shareError;
  Object? mineError;
  Object? updateError;
  Object? withdrawError;
  Object? loadError;

  Completer<void>? previewHold;
  Completer<void>? shareHold;
  Completer<void>? mineHold;
  Completer<void>? updateHold;
  Completer<void>? withdrawHold;

  List<MarketItemDto> mineItems = [];
  int mineLimit = 30;
  int _nextId = 100;

  /// Map of market item id -> local theme id (for `marketLoad`).
  final itemThemeIds = <String, String>{};

  /// Map of market item id -> keyboard layout json (for `marketLoad`).
  final itemKeyboardLayouts = <String, String>{};

  void _addPrototypeOwnThemes() {
    for (final (id, name, from, accent, radius, ownPic) in const [
      ('my.celadon', '青瓷 · 夏', 'keytao.celadon', '#0B7F73', 18, false),
      ('my.night', '夜航（副本）', 'keytao.night-watch', '#D87A32', null, false),
      ('my.mist', '山雾 · 自选图', 'keytao.celadon', '#176553', 14, true),
    ]) {
      final base = this.find(from);
      final source = jsonDecode(jsonEncode(base.source)) as Map<String, dynamic>
        ..['meta']['id'] = id
        ..['meta']['name'] = name;
      for (final layer in [source, source['light'], source['dark']]) {
        if (layer is! Map) continue;
        final common = Map<String, dynamic>.from(layer['common'] as Map? ?? {});
        common['accentColor'] = accent;
        if (radius != null) common['cornerRadius'] = radius;
        layer['common'] = common;
      }
      themes.add(
        SkinTheme(
          id,
          name,
          source,
          {'light': resolve(source, false), 'dark': resolve(source, true)},
          builtIn: false,
        ),
      );
      if (ownPic) ownPictureThemeIds.add(id);
    }
  }

  /// Populates the 3 prototype "我的分享" items matching `market-states.md`.
  void seedPrototypeMine(ShotController controller) {
    final kbLayout = controller.keyboards
        .firstWhere((k) => k.id == 'keytao.keytao30')
        .previewLayoutJson;
    mineItems = [
      MarketItemDto(
        id: 'm-01',
        kind: MarketKindDto.theme,
        name: '青瓷 · 夏',
        description: '调浅了强调色并增大圆角，更适合浅色壁纸。',
        author: const MarketAuthorDto(id: 'a-me', name: '键友'),
        formatVersion: 3,
        contentHash: 'a' * 64,
        contentBytes: BigInt.from(2048),
        publishedAt: '2026-12-26T08:00:00Z',
        status: MarketItemStatusDto.published,
      ),
      MarketItemDto(
        id: 'm-02',
        kind: MarketKindDto.keyboard,
        name: '键道分号自定义版',
        description: '空格上滑打开剪贴板，调窄回车键宽。',
        author: const MarketAuthorDto(id: 'a-me', name: '键友'),
        formatVersion: 2,
        contentHash: 'b' * 64,
        contentBytes: BigInt.from(4096),
        publishedAt: '2026-12-22T08:00:00Z',
        status: MarketItemStatusDto.published,
      ),
      MarketItemDto(
        id: 'm-03',
        kind: MarketKindDto.theme,
        name: '晚霞海面',
        description: '暖橘与玫红渐变底色，夜间柔和不刺眼。',
        author: const MarketAuthorDto(id: 'a-me', name: '键友'),
        formatVersion: 3,
        contentHash: 'c' * 64,
        contentBytes: BigInt.from(2048),
        publishedAt: '2026-12-18T08:00:00Z',
        status: MarketItemStatusDto.hidden,
        note: '介绍内容包含外部推广链接，已按规则下架',
      ),
    ];
    itemThemeIds['m-01'] = 'my.celadon';
    itemKeyboardLayouts['m-02'] = kbLayout;
    itemThemeIds['m-03'] = 'keytao.sunset';
  }

  /// Registers a custom keyboard on [controller] and in this mock core.
  KeyboardSummaryDto addOwnKeyboard(
    ShotController controller, {
    String id = 'custom.1',
    String name = '键道分号自定义版',
    String baseId = 'keytao.keytao30',
  }) {
    final base = controller.keyboards.firstWhere((k) => k.id == baseId);
    final custom = KeyboardSummaryDto(
      id: id,
      name: name,
      description: base.description,
      builtIn: false,
      current: false,
      hasMnemonics: base.hasMnemonics,
      recommendedSchemas: base.recommendedSchemas,
      previewLayoutJson: base.previewLayoutJson,
    );
    controller.keyboards = [...controller.keyboards, custom];
    customKeyboardLayouts[id] = base.previewLayoutJson;
    customKeyboardNames[id] = name;
    return custom;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final args = invocation.namedArguments;
    switch (invocation.memberName) {
      case #crateApiCoreAccountSession:
        return Future<AccountUserDto?>.value(account);
      case #crateApiCoreAccountRefresh:
        return Future<AccountUserDto?>.value(account);
      case #crateApiCoreAccountLogin:
        account = const AccountUserDto(
          id: 7,
          nickname: '键友',
          email: 'user@example.invalid',
        );
        return Future.value(account!);
      case #crateApiCoreAccountLogout:
        account = null;
        return Future<void>.value();
      case #crateApiCoreFetchAiEntitlement:
        return Future.value('{}');
      case #crateApiMarketMarketSharePreview:
        return _handleSharePreview(
          args[#kind] as MarketKindDto,
          args[#localId] as String,
        );
      case #crateApiMarketMarketShare:
        return _handleShare(
          args[#kind] as MarketKindDto,
          args[#localId] as String,
          args[#name] as String,
          args[#description] as String,
        );
      case #crateApiMarketMarketMine:
        return _handleMine();
      case #crateApiMarketMarketUpdate:
        return _handleUpdate(
          args[#id] as String,
          args[#name] as String?,
          args[#description] as String?,
        );
      case #crateApiMarketMarketWithdraw:
        return _handleWithdraw(args[#id] as String);
      case #crateApiMarketMarketLoad:
        return _handleLoad(args[#item] as MarketItemDto);
    }
    return super.noSuchMethod(invocation);
  }

  Future<MarketSharePreviewDto> _handleSharePreview(
    MarketKindDto kind,
    String localId,
  ) async {
    previewRequests.add((kind, localId));
    if (previewHold case final hold?) await hold.future;
    if (previewError case final error?) throw error;
    if (kind == MarketKindDto.theme) {
      final theme = this.find(localId);
      final light = _stripBackground(
        resolve(theme.source, false),
        ownPictureThemeIds.contains(localId),
      );
      final dark = _stripBackground(
        resolve(theme.source, true),
        ownPictureThemeIds.contains(localId),
      );
      return MarketSharePreviewDto(
        kind: kind,
        localId: localId,
        defaultName: theme.name,
        removedOwnPictures: ownPictureThemeIds.contains(localId),
        contentBytes: BigInt.from(1800),
        lightPreviewJson: jsonEncode(light),
        darkPreviewJson: jsonEncode(dark),
      );
    }
    final layoutJson = customKeyboardLayouts[localId] ?? '{}';
    final name = customKeyboardNames[localId] ?? localId;
    return MarketSharePreviewDto(
      kind: kind,
      localId: localId,
      defaultName: name,
      removedOwnPictures: false,
      contentBytes: BigInt.from(3200),
      keyboardPreview: KeyboardImportPreviewDto(
        id: localId,
        name: name,
        suggestedId: localId,
        suggestedName: name,
        conflict: false,
        builtInConflict: false,
        hasMnemonics: false,
        warnings: const [],
        previewLayoutJson: layoutJson,
      ),
    );
  }

  @override
  Map<String, dynamic> resolve(Map<String, dynamic> source, bool dark) {
    final look = super.resolve(source, dark);
    final font = look['font'];
    if (font is Map<String, dynamic>) {
      font['effectiveFamily'] ??= '.AppleSystemUIFont';
    }
    return look;
  }

  Map<String, dynamic> _stripBackground(
    Map<String, dynamic> look,
    bool strip,
  ) {
    if (!strip) return look;
    final copy = jsonDecode(jsonEncode(look)) as Map<String, dynamic>;
    (copy['panel'] as Map?)?.remove('backgroundImage');
    ((copy['mobile'] as Map?)?['keyboard'] as Map?)?.remove('backgroundImage');
    return copy;
  }

  Future<MarketItemDto> _handleShare(
    MarketKindDto kind,
    String localId,
    String name,
    String description,
  ) async {
    shareRequests.add(
      ShareRequest(
        kind: kind,
        localId: localId,
        name: name,
        description: description,
      ),
    );
    if (shareHold case final hold?) await hold.future;
    if (shareError case final error?) {
      if (error is MarketErrorDto &&
          error.code == MarketErrorCodeDto.unauthorized) {
        account = null;
      }
      throw error;
    }
    final hash = '${kind.name}:$localId'.padRight(64, '0').substring(0, 64);
    final existing = mineItems
        .where((item) => item.kind == kind && item.contentHash == hash)
        .firstOrNull;
    if (existing != null) return existing;
    final id = 'm-${_nextId++}';
    final created = MarketItemDto(
      id: id,
      kind: kind,
      name: name,
      description: description,
      author: MarketAuthorDto(id: 'a-me', name: account?.nickname ?? '键友'),
      formatVersion: kind == MarketKindDto.theme ? 3 : 2,
      contentHash: hash,
      contentBytes: BigInt.from(2048),
      publishedAt: '2026-12-28T09:00:00Z',
      status: MarketItemStatusDto.published,
    );
    mineItems = [created, ...mineItems];
    if (kind == MarketKindDto.theme) {
      itemThemeIds[id] = localId;
    } else if (customKeyboardLayouts[localId] case final layout?) {
      itemKeyboardLayouts[id] = layout;
    }
    return created;
  }

  Future<MarketMineResultDto> _handleMine() async {
    mineCalls++;
    if (mineHold case final hold?) await hold.future;
    if (mineError case final error?) {
      if (error is MarketErrorDto &&
          error.code == MarketErrorCodeDto.unauthorized) {
        account = null;
      }
      throw error;
    }
    return MarketMineResultDto(items: [...mineItems], limit: mineLimit);
  }

  Future<MarketItemDto> _handleUpdate(
    String id,
    String? name,
    String? description,
  ) async {
    updateRequests.add(
      UpdateRequest(id: id, name: name, description: description),
    );
    if (updateHold case final hold?) await hold.future;
    if (updateError case final error?) {
      if (error is MarketErrorDto &&
          error.code == MarketErrorCodeDto.unauthorized) {
        account = null;
      }
      throw error;
    }
    final index = mineItems.indexWhere((item) => item.id == id);
    if (index < 0) {
      throw const MarketErrorDto(
        code: MarketErrorCodeDto.notFound,
        message: '未找到该市场内容',
      );
    }
    final old = mineItems[index];
    final updated = MarketItemDto(
      id: old.id,
      kind: old.kind,
      name: name ?? old.name,
      description: description ?? old.description,
      author: old.author,
      formatVersion: old.formatVersion,
      contentHash: old.contentHash,
      contentBytes: old.contentBytes,
      publishedAt: old.publishedAt,
      status: old.status,
      note: old.note,
    );
    mineItems = [
      for (var i = 0; i < mineItems.length; i++)
        if (i == index) updated else mineItems[i],
    ];
    return updated;
  }

  Future<void> _handleWithdraw(String id) async {
    withdrawRequests.add(id);
    if (withdrawHold case final hold?) await hold.future;
    if (withdrawError case final error?) {
      if (error is MarketErrorDto &&
          error.code == MarketErrorCodeDto.unauthorized) {
        account = null;
      }
      throw error;
    }
    mineItems = [
      for (final item in mineItems)
        if (item.id != id) item,
    ];
  }

  Future<MarketLoadedItemDto> _handleLoad(MarketItemDto item) async {
    if (loadError case final error?) throw error;
    if (item.kind == MarketKindDto.theme) {
      final themeId = itemThemeIds[item.id] ?? 'keytao.celadon';
      final theme = this.find(themeId);
      return MarketLoadedItemDto(
        kind: MarketKindDto.theme,
        contentHash: item.contentHash,
        fromCache: true,
        lightPreviewJson: jsonEncode(resolve(theme.source, false)),
        darkPreviewJson: jsonEncode(resolve(theme.source, true)),
      );
    }
    final layoutJson = itemKeyboardLayouts[item.id] ?? '{}';
    return MarketLoadedItemDto(
      kind: MarketKindDto.keyboard,
      contentHash: item.contentHash,
      fromCache: true,
      keyboardPreview: KeyboardImportPreviewDto(
        id: item.id,
        name: item.name,
        suggestedId: item.id,
        suggestedName: item.name,
        conflict: false,
        builtInConflict: false,
        hasMnemonics: false,
        warnings: const [],
        previewLayoutJson: layoutJson,
      ),
    );
  }
}

/// Controller wired to [MarketShareCore] for widget tests.
class MarketShareController extends ShotController {
  MarketShareController(
    super.platform,
    this.core, {
    bool signedIn = true,
  }) {
    core.settings = uiSettings;
    if (signedIn) signIn();
  }

  final MarketShareCore core;

  @override
  Map<String, dynamic> resolveThemeEditorPreview({
    required Map<String, dynamic> source,
    required bool dark,
  }) => core.resolve(source, dark);

  @override
  Future<bool> login(String name, String password) async {
    if (loggingIn) return false;
    loggingIn = true;
    accountError = null;
    notifyListeners();
    try {
      accountUser = await core.noSuchMethod(
        Invocation.method(#crateApiCoreAccountLogin, const [], {
          #name: name,
          #password: password,
        }),
      ) as AccountUserDto;
      return true;
    } catch (failure) {
      accountError = failure.toString();
      return false;
    } finally {
      loggingIn = false;
      notifyListeners();
    }
  }

  @override
  Future<void> reloadAccountSession({bool checkSchemeProfile = true}) async {
    accountUser = core.account;
    notifyListeners();
  }
}

/// Pumps [child] inside the real [KeyTaoTheme] + [ShellFrame] environment.
Future<void> pumpMarketWidget(
  WidgetTester tester, {
  required MarketShareCore core,
  required MarketShareController controller,
  required Widget child,
  Size size = const Size(1200, 820),
  double textScale = 1.0,
  Brightness brightness = Brightness.light,
}) async {
  RustLib.initMock(api: core);
  addTearDown(RustLib.dispose);
  addTearDown(controller.dispose);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  final dispatcher = tester.platformDispatcher
    ..platformBrightnessTestValue = brightness;
  addTearDown(dispatcher.clearPlatformBrightnessTestValue);
  await tester.pumpWidget(
    MediaQuery(
      data: MediaQueryData(
        size: size,
        textScaler: TextScaler.linear(textScale),
      ),
      child: KeyTaoTheme(
        platform: controller.info.platform,
        scheme: brightness == Brightness.dark
            ? UiColorSchemeDto.dark
            : UiColorSchemeDto.light,
        home: ShellFrame(controller: controller, child: child),
      ),
    ),
  );
  await settleMarket(tester);
}

/// Advances frames without hanging on infinite pulse / spinner animations.
Future<void> settleMarket(WidgetTester tester, [int steps = 10]) async {
  for (var i = 0; i < steps; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}
