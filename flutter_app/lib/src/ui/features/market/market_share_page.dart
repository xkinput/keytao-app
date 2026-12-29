import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../../app/controller.dart';
import '../../../app/keyboard_variants.dart' show activeVariantOf;
import '../../../rust/api/core.dart' as core;
import '../../../rust/api/market.dart' as market;
import '../../../rust/api/market.dart'
    show MarketKindDto, MarketSharePreviewDto;
import '../../../rust/api/types.dart';
import '../../app_icons.dart';
import '../../components/components.dart';
import '../../shell_frame.dart' show openSubPage;
import '../account/login.dart';
import '../keyboard/keyboard_editor.dart';
import '../keyboard/keyboard_library_page.dart';
import '../keyboard/keyboard_pictures.dart';
import '../skin/theme_editor.dart';
import '../skin/theme_thumbnail.dart';
import 'market_mine_page.dart';
import 'market_share_support.dart';

/// Opens 「分享到在线市场」 as a sub-page.
Future<void> openMarketShare(
  BuildContext context,
  AppController controller, {
  MarketKindDto? kind,
  String? localId,
}) => openSubPage(
  context,
  controller,
  (_) => MarketSharePage(
    controller: controller,
    kind: kind,
    localId: localId,
  ),
);

/// Share an own theme or own keyboard to the online market.
class MarketSharePage extends StatefulWidget {
  const MarketSharePage({
    super.key,
    required this.controller,
    this.kind,
    this.localId,
  });

  final AppController controller;
  final MarketKindDto? kind;
  final String? localId;

  @override
  State<MarketSharePage> createState() => _MarketSharePageState();
}

class _MarketSharePageState extends State<MarketSharePage> {
  final _name = TextEditingController();
  final _description = TextEditingController();

  late MarketKindDto _kind = widget.kind ?? MarketKindDto.theme;
  String? _pickedId;
  bool get _locked => widget.kind != null && widget.localId != null;

  List<ThemeSummaryDto> _ownThemes = const [];
  List<KeyboardSummaryDto> _ownKeyboards = const [];
  bool _loadingOwn = true;

  MarketSharePreviewDto? _preview;
  bool _loadingPreview = false;
  String? _previewError;
  int _previewRequestId = 0;

  bool _submitting = false;
  bool _submitted = false;
  bool _limitReached = false;
  bool _authEnded = false;
  String? _bannerError;
  String? _fieldError;
  bool _nameEditedByUser = false;

  AppController get _controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _pickedId = widget.localId;
    _controller.addListener(_controllerChanged);
    if (_locked) {
      _loadingOwn = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_loadPreview(fillName: true));
      });
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_loadOwnItems(initial: true));
      });
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_controllerChanged);
    _name.dispose();
    _description.dispose();
    super.dispose();
  }

  void _controllerChanged() {
    if (!mounted) return;
    if (_authEnded && _controller.accountUser != null) {
      setState(() {
        _authEnded = false;
        _bannerError = null;
      });
    }
    if (!_locked) {
      final keyboards = _controller.keyboards
          .where((k) => !k.builtIn)
          .toList();
      if (!_sameKeyboardIds(keyboards, _ownKeyboards)) {
        setState(() => _ownKeyboards = keyboards);
        if (_kind == MarketKindDto.keyboard &&
            (_pickedId == null ||
                !keyboards.any((k) => k.id == _pickedId))) {
          _selectFirstForCurrentKind(fillName: !_nameEditedByUser);
        }
      }
    }
  }

  bool _sameKeyboardIds(
    List<KeyboardSummaryDto> a,
    List<KeyboardSummaryDto> b,
  ) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].id != b[i].id || a[i].name != b[i].name) return false;
    }
    return true;
  }

  Future<void> _loadOwnItems({bool initial = false}) async {
    if (!mounted) return;
    setState(() => _loadingOwn = true);
    List<ThemeSummaryDto> ownThemes = _ownThemes;
    try {
      final allThemes = await core.getThemeLibrary();
      ownThemes = [
        for (final theme in allThemes)
          if (!theme.builtIn) theme,
      ];
    } catch (_) {
      ownThemes = const [];
    }
    if (!mounted) return;
    final ownKeyboards = [
      for (final keyboard in _controller.keyboards)
        if (!keyboard.builtIn) keyboard,
    ];
    setState(() {
      _ownThemes = ownThemes;
      _ownKeyboards = ownKeyboards;
      _loadingOwn = false;
    });

    final currentList = _kind == MarketKindDto.theme
        ? ownThemes.map((t) => (id: t.id, name: t.name)).toList()
        : ownKeyboards.map((k) => (id: k.id, name: k.name)).toList();

    final validPicked = _pickedId != null &&
        currentList.any((entry) => entry.id == _pickedId);
    if (!validPicked) {
      _selectFirstForCurrentKind(fillName: initial || !_nameEditedByUser);
    } else if (_preview == null && !_loadingPreview) {
      unawaited(_loadPreview(fillName: initial && _name.text.isEmpty));
    }
  }

  void _selectFirstForCurrentKind({required bool fillName}) {
    final first = _kind == MarketKindDto.theme
        ? (_ownThemes.isEmpty
              ? null
              : (id: _ownThemes.first.id, name: _ownThemes.first.name))
        : (_ownKeyboards.isEmpty
              ? null
              : (id: _ownKeyboards.first.id, name: _ownKeyboards.first.name));
    setState(() {
      _pickedId = first?.id;
      _preview = null;
      _previewError = null;
      _fieldError = null;
      if (fillName) {
        _name.text = first?.name ?? '';
        _nameEditedByUser = false;
      }
    });
    if (first != null) {
      unawaited(_loadPreview(fillName: fillName));
    } else {
      _previewRequestId++;
      if (mounted) setState(() => _loadingPreview = false);
    }
  }

  void _onKindChanged(MarketKindDto next) {
    if (next == _kind || _submitting) return;
    setState(() {
      _kind = next;
      _fieldError = null;
      if (!_limitReached) _bannerError = null;
    });
    _selectFirstForCurrentKind(fillName: true);
  }

  void _onPick(String id, String name) {
    if (id == _pickedId || _submitting) return;
    setState(() {
      _pickedId = id;
      _preview = null;
      _previewError = null;
      _fieldError = null;
      _name.text = name;
      _nameEditedByUser = false;
    });
    unawaited(_loadPreview(fillName: true));
  }

  Future<void> _loadPreview({required bool fillName}) async {
    final localId = _pickedId;
    if (localId == null) return;
    final requestId = ++_previewRequestId;
    setState(() {
      _loadingPreview = true;
      _previewError = null;
    });
    try {
      final preview = await market.marketSharePreview(
        kind: _kind,
        localId: localId,
      );
      if (!mounted || requestId != _previewRequestId) return;
      setState(() {
        _preview = preview;
        _loadingPreview = false;
        if (fillName && !_nameEditedByUser && preview.defaultName.isNotEmpty) {
          _name.text = preview.defaultName;
        }
      });
    } catch (failure) {
      if (!mounted || requestId != _previewRequestId) return;
      final classified = classifyMarketError(failure);
      setState(() {
        _preview = null;
        _loadingPreview = false;
        _previewError = classified.message;
      });
    }
  }

  void _handleShareTap() {
    if (_submitting || _submitted || _limitReached) return;
    final name = _name.text.trim();
    final desc = _description.text.trim();
    if (name.isEmpty || marketCharCount(name) > marketNameMaxChars) {
      setState(() => _fieldError = '请填写 1 到 64 个字符的名称');
      return;
    }
    if (marketCharCount(desc) > marketDescriptionMaxChars) {
      setState(() => _fieldError = '介绍不能超过 200 个字符');
      return;
    }
    if (_pickedId == null || _preview == null) return;

    if (_controller.accountUser == null) {
      unawaited(
        showAccountDialog(
          context,
          _controller,
          onSignedIn: () {
            if (mounted) unawaited(_submit());
          },
        ),
      );
      return;
    }
    unawaited(_submit());
  }

  Future<void> _submit() async {
    if (_submitting || _submitted) return;
    final localId = _pickedId;
    if (localId == null || _preview == null) return;
    final name = _name.text.trim();
    final desc = _description.text.trim();
    if (name.isEmpty || marketCharCount(name) > marketNameMaxChars) {
      setState(() => _fieldError = '请填写 1 到 64 个字符的名称');
      return;
    }
    if (marketCharCount(desc) > marketDescriptionMaxChars) {
      setState(() => _fieldError = '介绍不能超过 200 个字符');
      return;
    }
    setState(() {
      _submitting = true;
      _bannerError = null;
      _fieldError = null;
      _authEnded = false;
    });
    try {
      await market.marketShare(
        kind: _kind,
        localId: localId,
        name: name,
        description: desc,
      );
      if (!mounted) return;
      _submitted = true;
      notifyMarketCatalogChanged(_controller);
      final navigator = Navigator.of(context);
      showToast(context, '已分享');
      if (openMarketMineCount > 0 && navigator.canPop()) {
        navigator.pop();
      } else if (navigator.canPop()) {
        final navContext = navigator.context;
        navigator.pop();
        if (navContext.mounted) {
          unawaited(openMarketMine(navContext, _controller));
        }
      } else {
        unawaited(openMarketMine(context, _controller));
      }
    } catch (failure) {
      if (!mounted) return;
      final classified = classifyMarketError(failure);
      if (classified.isUnauthorized) {
        await _controller.reloadAccountSession(checkSchemeProfile: false);
        if (!mounted) return;
      }
      setState(() {
        _submitting = false;
        if (classified.atField) {
          _fieldError = classified.message;
        } else {
          _bannerError = classified.message;
          _limitReached = classified.isLimitReached;
          _authEnded = classified.isUnauthorized;
        }
      });
    }
  }

  Future<void> _openCreateOwn() async {
    if (_kind == MarketKindDto.theme) {
      await showThemeEditorDialog(context, controller: _controller);
    } else {
      final current =
          _controller.keyboards.where((k) => k.current).firstOrNull ??
          _controller.keyboards.firstOrNull;
      if (current != null) {
        await openKeyboardEditor(
          context,
          _controller,
          id: activeVariantOf(current)?.id ?? current.id,
        );
      } else {
        await openKeyboardLibrary(context, _controller);
      }
    }
    if (mounted && !_locked) {
      await _loadOwnItems();
    }
  }

  @override
  Widget build(BuildContext context) {
    final width = WidthClass.of(context);
    final wide = width >= WidthClass.expanded;
    final picker = _locked ? null : _buildPicker(context);
    final stages = _buildPreviewStages(context);
    final form = _buildForm(context);

    return PageScaffold(
      key: const ValueKey('market-share-page'),
      title: '分享到在线市场',
      onBack: () => Navigator.maybePop(context),
      gap: AppSpace.s16,
      children: [
        if (wide)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: width.gutter,
            children: [
              Expanded(
                flex: 7,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: AppSpace.s12,
                  children: [?stages],
                ),
              ),
              Expanded(
                flex: 5,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: AppSpace.s16,
                  children: [?picker, form],
                ),
              ),
            ],
          )
        else ...[
          ?picker,
          ?stages,
          form,
        ],
      ],
    );
  }

  Widget _buildPicker(BuildContext context) {
    final columns = WidthClass.of(context) == WidthClass.compact ? 2 : 3;
    final isTheme = _kind == MarketKindDto.theme;
    final empty = isTheme ? _ownThemes.isEmpty : _ownKeyboards.isEmpty;

    Widget content;
    if (_loadingOwn) {
      content = const AppCard(
        children: [Skeleton(lines: 3, label: '正在加载可分享项目…')],
      );
    } else if (empty) {
      content = AppCard(
        children: [
          EmptyState(
            icon: isTheme ? AppIcons.palette : AppIcons.keyboard,
            title: isTheme ? '还没有可分享的个人主题' : '还没有可分享的自定义键盘',
            actions: [
              AppButton(
                isTheme ? '编辑主题' : '编辑键盘',
                key: const ValueKey('market-share-create-own'),
                icon: AppIcons.pencil,
                onPress: _submitting ? null : _openCreateOwn,
              ),
            ],
          ),
        ],
      );
    } else {
      final kbTheme = isTheme
          ? null
          : keyboardPreviewTheme(context, _controller);
      final schemeName = isTheme ? null : keyboardSchemeName(_controller);
      content = Semantics(
        container: true,
        label: '选择要分享的项目',
        child: LayoutBuilder(
          builder: (context, constraints) {
            const gap = AppSpace.s12;
            final itemWidth =
                (constraints.maxWidth - gap * (columns - 1)) / columns;
            return Wrap(
              spacing: gap,
              runSpacing: gap,
              children: [
                if (isTheme)
                  for (final theme in _ownThemes)
                    SizedBox(
                      width: itemWidth - 0.01,
                      child: _PickCard(
                        key: ValueKey('market-pick-theme-${theme.id}'),
                        name: theme.name,
                        selected: theme.id == _pickedId,
                        aspectRatio: ThemeThumbnail.ratio,
                        thumb: ThemeThumbnail(
                          controller: _controller,
                          theme: theme,
                        ),
                        onPress: _submitting
                            ? null
                            : () => _onPick(theme.id, theme.name),
                      ),
                    )
                else
                  for (final keyboard in _ownKeyboards)
                    SizedBox(
                      width: itemWidth - 0.01,
                      child: _PickCard(
                        key: ValueKey('market-pick-keyboard-${keyboard.id}'),
                        name: keyboard.name,
                        selected: keyboard.id == _pickedId,
                        aspectRatio: KeyboardThumb.ratio,
                        thumb: ColoredBox(
                          color: AppPalette.of(context).stageFill,
                          child: KeyboardThumb(
                            controller: _controller,
                            theme: kbTheme!,
                            schemeName: schemeName!,
                            keyboard: keyboard,
                          ),
                        ),
                        onPress: _submitting
                            ? null
                            : () => _onPick(keyboard.id, keyboard.name),
                      ),
                    ),
              ],
            );
          },
        ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: AppSpace.s16,
      children: [
        Segmented<MarketKindDto>(
          key: const ValueKey('market-share-kind'),
          label: '选择类型',
          full: true,
          options: const {
            MarketKindDto.theme: '主题',
            MarketKindDto.keyboard: '键盘',
          },
          value: _kind,
          onChanged: _submitting ? null : _onKindChanged,
        ),
        content,
      ],
    );
  }

  Widget? _buildPreviewStages(BuildContext context) {
    if (_pickedId == null) return null;
    final touch = AppDensity.of(context).isTouch;
    final palette = AppPalette.of(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final preview = _preview;

    if (_previewError case final error? when !_loadingPreview) {
      return NoticeBanner(
        key: const ValueKey('market-share-preview-error'),
        tone: Tone.error,
        title: error,
        actions: [
          AppButton(
            '重试',
            icon: AppIcons.refresh,
            onPress: () => _loadPreview(fillName: !_nameEditedByUser),
          ),
        ],
      );
    }

    if (_kind == MarketKindDto.theme) {
      final resolved = preview == null
          ? null
          : decodePreviewTheme(
              isDark ? preview.darkPreviewJson : preview.lightPreviewJson,
            );
      final loading = _loadingPreview || resolved == null;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpace.s12,
        children: [
          if (!touch)
            PreviewStage.candidate(
              label: '桌面候选框预览',
              loading: loading,
              child: loading
                  ? null
                  : buildMarketCandidatePreview(
                      controller: _controller,
                      theme: resolved,
                    ),
            ),
          PreviewStage.keyboard(
            label: '移动端键盘预览',
            loading: loading,
            child: loading
                ? null
                : buildMarketThemeKeyboardPreview(
                    controller: _controller,
                    theme: resolved,
                  ),
          ),
          if (preview?.removedOwnPictures == true)
            Text(
              '自己的背景图不会分享',
              key: const ValueKey('market-own-picture-note'),
              style: AppType.caption.copyWith(color: palette.muted),
            ),
        ],
      );
    }

    final kbPreview = preview?.keyboardPreview;
    final loading = _loadingPreview || kbPreview == null;
    return PreviewStage.keyboard(
      label: '键盘预览',
      loading: loading,
      child: loading
          ? null
          : KeyboardPicture(
              controller: _controller,
              theme: keyboardPreviewTheme(context, _controller),
              schemeName: keyboardSchemeName(_controller),
              layoutJson: kbPreview.previewLayoutJson,
              mnemonics: false,
            ),
    );
  }

  Widget _buildForm(BuildContext context) {
    final touch = AppDensity.of(context).isTouch;
    final canSubmit =
        _pickedId != null &&
        _preview != null &&
        !_loadingPreview &&
        !_limitReached &&
        !_submitted;

    return AppCard(
      children: [
        Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: AppSpace.s16,
          children: [
            if (_bannerError case final error?)
              NoticeBanner(
                key: const ValueKey('market-share-error-banner'),
                tone: Tone.error,
                title: error,
                actions: [
                  if (_authEnded)
                    AppButton(
                      '登录',
                      key: const ValueKey('market-share-relogin'),
                      rank: ButtonRank.primary,
                      onPress: _submitting
                          ? null
                          : () => showAccountDialog(
                              context,
                              _controller,
                              onSignedIn: () {
                                if (mounted) unawaited(_submit());
                              },
                            ),
                    ),
                ],
              ),
            MarketCountedField(
              fieldKey: const ValueKey('market-share-name'),
              label: '名称',
              maxChars: marketNameMaxChars,
              controller: _name,
              placeholder: '输入名称',
              enabled: !_submitting,
              textInputAction: TextInputAction.next,
              onChanged: (_) {
                _nameEditedByUser = true;
                if (_fieldError != null) setState(() => _fieldError = null);
              },
            ),
            MarketCountedField(
              fieldKey: const ValueKey('market-share-desc'),
              label: '介绍',
              maxChars: marketDescriptionMaxChars,
              controller: _description,
              placeholder: '简单介绍一下特点（可选）',
              lines: 4,
              enabled: !_submitting,
              error: _fieldError,
              onChanged: (_) {
                if (_fieldError != null) setState(() => _fieldError = null);
              },
            ),
            Align(
              alignment: touch
                  ? Alignment.center
                  : AlignmentDirectional.centerStart,
              child: AppButton(
                '分享',
                key: const ValueKey('market-share-submit'),
                rank: ButtonRank.primary,
                icon: AppIcons.upload,
                block: touch,
                busy: _submitting,
                onPress: canSubmit ? _handleShareTap : null,
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _PickCard extends StatelessWidget {
  const _PickCard({
    super.key,
    required this.name,
    required this.selected,
    required this.aspectRatio,
    required this.thumb,
    required this.onPress,
  });

  final String name;
  final bool selected;
  final double aspectRatio;
  final Widget thumb;
  final VoidCallback? onPress;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Pressable(
      label: name,
      radius: AppRadius.md,
      checked: selected,
      exclusive: true,
      onPress: onPress,
      builder: (context, state) {
        final hovered =
            state == PressState.hovered || state == PressState.pressed;
        return Container(
          clipBehavior: Clip.antiAlias,
          decoration: AppDecoration(
            color: palette.surfaceFill,
            gradient: selected ? palette.softFill : null,
            border: selected
                ? palette.accentUi
                : hovered
                ? palette.edge
                : palette.line,
            highlight: palette.highlight,
            radius: AppRadius.md,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AspectRatio(
                aspectRatio: aspectRatio,
                child: DecoratedBox(
                  decoration: BoxDecoration(color: palette.stageFill),
                  child: thumb,
                ),
              ),
              Container(
                constraints: const BoxConstraints(minHeight: 40),
                padding: const EdgeInsets.all(AppSpace.s8),
                decoration: BoxDecoration(
                  border: Border(top: BorderSide(color: palette.line)),
                ),
                child: Row(
                  spacing: AppSpace.s4,
                  children: [
                    Expanded(
                      child: Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppType.body.copyWith(
                          color: selected ? palette.onAccentSoft : palette.ink,
                        ),
                      ),
                    ),
                    if (selected)
                      Icon(
                        AppIcons.check,
                        size: AppIconSize.small,
                        color: palette.accentUi,
                      ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
